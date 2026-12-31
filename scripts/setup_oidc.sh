#!/usr/bin/env bash
# Jednorazowa konfiguracja wdrożeń z GitHub Actions (.github/workflows/deploy.yml):
# konto usługi, bucket na state, OIDC (Workload Identity Federation), zmienne
# i środowisko production. Można uruchamiać wielokrotnie.
#
# Uruchamia administrator, nie CI:
#   gcloud auth login
#   gh auth login
#   ./scripts/setup_oidc.sh <project_id>
#
# Klucz SSH z innego miejsca: SSH_PUB_KEY_PATH=~/.ssh/inny.pub ./scripts/setup_oidc.sh ...
#
# Pula OIDC może być wspólna z innymi repozytoriami w projekcie. Provider, konto
# i bucket są osobne, a istniejącego providera dla innego repo skrypt nie zmienia.

set -euo pipefail

PROJECT_ID="${1:?Podaj project_id}"
SSH_PUB_KEY_PATH="${SSH_PUB_KEY_PATH:-$HOME/.ssh/id_ed25519.pub}"
REGION="europe-west1"
NAME="one-click-deploy"
BUCKET="${PROJECT_ID}-${NAME}-tfstate"
STATE_PREFIX="$NAME"
SA_NAME="${NAME}-ci"
SA="${SA_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"
POOL="github-pool"
PROVIDER="$NAME"

# Każde polecenie gcloud działa na tym projekcie, niezależnie od `gcloud config`
export CLOUDSDK_CORE_PROJECT="$PROJECT_ID"

die() {
  echo "Błąd: $*" >&2
  exit 1
}

# Świeżo utworzone konto bywa przez chwilę niewidoczne dla IAM
retry() {
  local i
  for i in 1 2 3 4 5; do
    "$@" >/dev/null && return 0
    echo "    próba ${i}/5 nieudana, czekam 10 s..."
    sleep 10
  done
  die "nie udało się: $*"
}

# ── Sprawdzenie przed zmianami ────────────────────────────────────────────────
cd "$(dirname "${BASH_SOURCE[0]}")/.."

# Repo bierzemy z origin: w forku samo `gh repo view` może wskazać repo źródłowe.
ORIGIN="$(git remote get-url origin)"
REPO="$(gh repo view "$ORIGIN" --json nameWithOwner --jq .nameWithOwner)"
PERMISSION="$(gh repo view "$ORIGIN" --json viewerPermission --jq .viewerPermission)"
[[ "$PERMISSION" == "ADMIN" ]] || die "nie jesteś administratorem ${REPO}"

[[ -f "$SSH_PUB_KEY_PATH" ]] ||
  die "brak ${SSH_PUB_KEY_PATH}. Utwórz klucz (ssh-keygen -t ed25519) albo podaj SSH_PUB_KEY_PATH"
SSH_PUBLIC_KEY="$(<"$SSH_PUB_KEY_PATH")"
[[ "$SSH_PUBLIC_KEY" =~ ^(ssh-|ecdsa-|sk-) && "$SSH_PUBLIC_KEY" != *$'\n'* ]] ||
  die "${SSH_PUB_KEY_PATH} nie jest pojedynczym publicznym kluczem SSH"

PROJECT_NUMBER="$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)')"
POOL_PATH="projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/${POOL}"
CONDITION="assertion.repository=='${REPO}'"

current_project="$(gh variable list --repo "$REPO" --json name,value \
  --jq '.[] | select(.name == "GCP_PROJECT_ID") | .value')"

echo "Konto gcloud:  $(gcloud config get-value account 2>/dev/null)"
echo "Projekt GCP:   ${PROJECT_ID}"
echo "Repo GitHub:   ${REPO} (zmienne CI zostaną ustawione lub nadpisane)"
echo "Konto CI:      ${SA}"
echo "Bucket state:  gs://${BUCKET} (prefix: ${STATE_PREFIX})"
if [[ -n "$current_project" && "$current_project" != "$PROJECT_ID" ]]; then
  echo "UWAGA: CI wdraża teraz do projektu ${current_project}. Po zmianie zacznie od pustego state."
fi
read -r -p "Kontynuować? [t/N] " answer
case "$answer" in
  t | T | tak) ;;
  *) die "przerwano" ;;
esac

# ── GCP: API, konto, bucket ───────────────────────────────────────────────────
echo "==> Włączanie API"
gcloud services enable \
  cloudresourcemanager.googleapis.com \
  compute.googleapis.com \
  iam.googleapis.com \
  iamcredentials.googleapis.com \
  serviceusage.googleapis.com \
  storage.googleapis.com \
  sts.googleapis.com

# Najpierw OIDC: konflikt providera przerywa skrypt, zanim nadamy role.
echo "==> OIDC dla ${REPO}"
if ! gcloud iam workload-identity-pools describe "$POOL" --location=global >/dev/null 2>&1; then
  gcloud iam workload-identity-pools create "$POOL" --location=global
fi
if existing="$(gcloud iam workload-identity-pools providers describe "$PROVIDER" \
  --location=global --workload-identity-pool="$POOL" \
  --format='value(attributeCondition)' 2>/dev/null)"; then
  [[ "$existing" == "$CONDITION" ]] ||
    die "provider ${PROVIDER} istnieje z innym warunkiem (${existing}); nie nadpisuję go"
  echo "    provider ${PROVIDER} już istnieje"
else
  # Warunek wpuszcza tylko tokeny z tego jednego repo
  gcloud iam workload-identity-pools providers create-oidc "$PROVIDER" \
    --location=global --workload-identity-pool="$POOL" \
    --issuer-uri="https://token.actions.githubusercontent.com" \
    --attribute-mapping="google.subject=assertion.sub,attribute.repository=assertion.repository" \
    --attribute-condition="$CONDITION"
fi

echo "==> Konto CI: ${SA}"
if ! gcloud iam service-accounts describe "$SA" >/dev/null 2>&1; then
  gcloud iam service-accounts create "$SA_NAME" --display-name="GitHub Actions: ${NAME}"
fi

# Role obejmują cały projekt, więc konto sięga też do bucketów i kont usługi
# innych aplikacji w tym samym projekcie. Używaj tylko projektu szkoleniowego.
# editor zamiast węższych ról (compute.admin itd.), bo konto kursanta może nadawać
# tylko role z listy administratora. storage.admin jest potrzebny do IAM bucketów.
for role in \
  roles/editor \
  roles/storage.admin; do
  echo "    ${role}"
  retry gcloud projects add-iam-policy-binding "$PROJECT_ID" \
    --member="serviceAccount:${SA}" --role="$role" --condition=None
done

retry gcloud iam service-accounts add-iam-policy-binding "$SA" \
  --role=roles/iam.workloadIdentityUser \
  --member="principalSet://iam.googleapis.com/${POOL_PATH}/attribute.repository/${REPO}"

echo "==> Bucket na state: gs://${BUCKET}"
if ! gcloud storage buckets describe "gs://${BUCKET}" >/dev/null 2>&1; then
  gcloud storage buckets create "gs://${BUCKET}" --location="$REGION" \
    --uniform-bucket-level-access --public-access-prevention
fi
gcloud storage buckets update "gs://${BUCKET}" --versioning

# ── GitHub: zmienne, klucz planu, środowisko ──────────────────────────────────
echo "==> Zmienne w ${REPO}"
gh variable set GCP_PROJECT_ID --repo "$REPO" --body "$PROJECT_ID"
gh variable set GCP_WORKLOAD_IDENTITY_PROVIDER --repo "$REPO" --body "${POOL_PATH}/providers/${PROVIDER}"
gh variable set GCP_SERVICE_ACCOUNT --repo "$REPO" --body "$SA"
gh variable set TF_STATE_BUCKET --repo "$REPO" --body "$BUCKET"
gh variable set TF_STATE_PREFIX --repo "$REPO" --body "$STATE_PREFIX"
gh variable set SSH_PUBLIC_KEY --repo "$REPO" --body "$SSH_PUBLIC_KEY"

secrets="$(gh secret list --repo "$REPO" --json name --jq '.[].name')"
if ! grep -qx PLAN_ENCRYPTION_KEY <<<"$secrets"; then
  # Przez stdin, żeby klucz nie był widoczny na liście procesów
  openssl rand -base64 32 | gh secret set PLAN_ENCRYPTION_KEY --repo "$REPO"
fi

echo "==> Środowisko production"
environments="$(gh api "repos/${REPO}/environments" --jq '.environments[]?.name')"
if ! grep -qx production <<<"$environments"; then
  user_id="$(gh api user --jq .id)"
  gh api --method PUT "repos/${REPO}/environments/production" --input - >/dev/null \
    <<<"{\"reviewers\":[{\"type\":\"User\",\"id\":${user_id}}]}"
  echo "    utworzone, wdrożenia zatwierdza $(gh api user --jq .login)"
else
  # PUT nadpisałby istniejące reguły, więc tylko sprawdzamy
  reviewers="$(gh api "repos/${REPO}/environments/production" \
    --jq '[.protection_rules[]? | select(.type == "required_reviewers")] | length')"
  if [[ "$reviewers" == "0" ]]; then
    echo "UWAGA: production nie wymaga zatwierdzenia. Włącz Required reviewers w Settings > Environments."
  fi
fi

# ── Co zostało ────────────────────────────────────────────────────────────────
echo "==> Gotowe"
missing=()
for name in AIRFLOW_ADMIN_PASSWORD AIRFLOW_ANALYST_PASSWORD JUPYTERHUB_ADMIN_PASSWORD \
  JUPYTERHUB_ANALYST_PASSWORD GRAFANA_ADMIN_PASSWORD; do
  grep -qx "$name" <<<"$secrets" || missing+=("$name")
done
if ((${#missing[@]})); then
  echo "Brakuje haseł. Ustaw je (gh zapyta o wartość):"
  printf '  gh secret set %s --repo '"$REPO"'\n' "${missing[@]}"
fi
if [[ -f terraform/terraform.tfstate ]]; then
  echo "UWAGA: istnieje lokalny state. Zmigruj go przed pierwszym uruchomieniem CI (README: Zdalny state)."
fi
echo "Potem uruchom Deploy bez zaznaczania pól: https://github.com/${REPO}/actions/workflows/deploy.yml"
