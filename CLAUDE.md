# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

Infrastruktura kursu Apache Airflow: klaster Kubernetes (kubeadm, 1 master + 2 workery na GCE) stawiany Terraformem, a na nim Airflow, JupyterHub i monitoring. Komentarze, logi i dokumentacja są po polsku — trzymaj się tego.

## Zmiany infrastruktury: wyłącznie przez GitHub Actions

Każda zmiana infrastruktury (zasoby GCP, state Terraforma, klaster) przechodzi przez commit, PR i workflow GitHub Actions. Lokalnie wolno tylko lintować i czytać.

Wdraża `.github/workflows/deploy.yml`, uruchamiany ręcznie (`workflow_dispatch`). Joby: `lint` → `plan` → `apply` (`main` i `run_apply`, po zatwierdzeniu w środowisku `production`) → `smoke-test` (`main` i `run_smoke_test`); oba pola są domyślnie wyłączone. Nie uruchamiaj go z `run_apply` bez wyraźnej prośby użytkownika i nie zatwierdzaj wdrożenia za niego. Wymagane zmienne i sekrety opisuje README.

State leży w GCS (`backend "gcs" {}`), a bucket i prefix podaje się w `terraform init`. Wcześniejszy lokalny state migruje administrator przed pierwszym uruchomieniem CI (README, „Zdalny state”), nie Claude. Repo jest publiczne, więc logi i artefakty workflow też. Plik planu zawiera hasła jawnym tekstem, dlatego do artefaktu trafia tylko zaszyfrowany (`PLAN_ENCRYPTION_KEY`), a `apply` wypisuje wyłącznie wybrane outputy.

Nie uruchamiaj lokalnie, nawet jeśli README to pokazuje:

- `scripts/deploy.sh` (robi `terraform apply -auto-approve`) ani `scripts/destroy.sh`
- `scripts/setup_oidc.sh` (jednorazowa konfiguracja CI: IAM, bucket na state, zmienne w GitHubie; uruchamia ją administrator, reguły `deny` jej nie blokują)
- `terraform apply`, `destroy`, `import`, `refresh`, `taint`/`untaint`, `state mv/rm/push`, `force-unlock`, `init -migrate-state`
- `scripts/green-blue-switch.sh deploy|switch|rollback`, `helm install/upgrade/uninstall/rollback`, `kubectl apply/patch/scale/delete/edit/exec`
- modyfikujących poleceń `gcloud` i `gsutil` (create, delete, update, IAM, `cp`/`rm` do bucketów)

### Blokada w `.claude/settings.json`

Te operacje oraz odczyt `.env` blokuje `permissions.deny` w `.claude/settings.json`, także z flagami globalnymi (`terraform -chdir=...`, `kubectl -n ...`), przez `bash <skrypt>` i w poleceniach łączonych (`&&`, `;`, `|`). Polecenia z sekcji „Lint” i „Odczyt” działają, w tym `green-blue-switch.sh status`.

- Odmowa jest zamierzona: nie obchodź jej inną formą polecenia, tylko przygotuj zmianę w kodzie.
- Reguły dopasowują tekst polecenia, więc nie są granicą bezpieczeństwa. Nie łapią np. `/usr/bin/terraform apply`, `bash -c "terraform apply"`, `ssh <master> 'kubectl delete ...'` ani skryptu w Pythonie czytającego `.env`. Zakaz obowiązuje także wtedy.
- Blokowane są też niegroźne warianty: `gsutil cp` i `gcloud storage cp` w obie strony, `kubectl apply --dry-run`, `kubectl -n <ns> auth can-i create ...` (tu podaj `-n` na końcu).
- `*` na końcu reguły obejmuje polecenie bez argumentów tylko wtedy, gdy jest jedynym `*`. Reguła z `*` w środku wymaga pary: `Bash(terraform -chdir=* apply)` i `Bash(terraform -chdir=* apply *)`.

## Polecenia

### Lint

W repo nie ma testów. Lint uruchamia `.github/workflows/lint.yml` na PR-ach do `main` i przez `workflow_call`, bez sekretów repozytorium. Wersje narzędzi są przypięte w workflow, a pluginu Google dla TFLint w `terraform/.tflint.hcl`; lokalnie używaj tych samych. Reguły Pythona są w `ruff.toml`. Uruchamiaj z katalogu głównego:

```bash
# Terraform
terraform fmt -check -recursive terraform/          # bez -check, żeby naprawić
terraform -chdir=terraform init -backend=false
terraform -chdir=terraform validate
tflint --chdir=terraform --init                      # pobiera plugin Google
tflint --chdir=terraform

# Bash
bash -n scripts/<plik>.sh                           # sama składnia
shellcheck -S warning -e SC2034 scripts/*.sh

# Python
ruff check .                                        # --fix, żeby naprawić
ruff format --check .                               # nie ma tego w CI

# YAML (Helm values i manifesty)
yamllint -d relaxed helm k8s .github/workflows
```

Zastane błędy zgłasza `ruff format` (3 pliki) i `shellcheck` bez wykluczenia SC2034 (nieużywane zmienne w `master-init.sh`); `yamllint` wypisuje ostrzeżenia o długości linii, które nie przerywają CI. Nie mieszaj porządków z inną zmianą w jednym commicie.

`stress_test.py` to nie test kodu: obciąża żywy klaster Spark Connect, którego obecna infrastruktura już nie stawia.

### Odczyt

```bash
# Terraform (plan wymaga project_id i pięciu haseł, np. przez TF_VAR_*; poniższe wymagają init ze zdalnym state)
terraform -chdir=terraform init -backend-config="bucket=<BUCKET>" -backend-config="prefix=<PREFIX>"
terraform -chdir=terraform plan -var="project_id=<PROJECT_ID>"
terraform -chdir=terraform output
terraform -chdir=terraform state list

# GCP
gcloud compute instances list --project=<PROJECT_ID>
gcloud compute firewall-rules list --project=<PROJECT_ID>
gsutil ls gs://<PROJECT_ID>-airflow-spark-course-dags/dags/

# Klaster
./scripts/green-blue-switch.sh status
kubectl get nodes -o wide
kubectl get pods -A
kubectl logs -n airflow -l component=scheduler --tail=100
ssh ubuntu@<MASTER_IP> 'tail -n 100 /var/log/master-init.log'    # na workerach: /var/log/worker-init.log
```

Hasła wypisują w jawnej postaci: `terraform state pull`, `terraform show -json`, `gcloud compute instances describe` (metadane mastera) i koniec `master-init.log`. Nie wklejaj ich wyniku do PR-ów ani issue.

## Architektura

Terraform tworzy tylko sieć, buckety i maszyny. Cały klaster i aplikacje instaluje `scripts/master-init.sh` jako startup script:

1. `terraform/vms.tf` przekazuje parametry i hasła jako metadane instancji `tf_*`; skrypty czytają je z metadata servera.
2. Master robi `kubeadm init` i zapisuje `join-command.sh` oraz `admin.conf` (pełny dostęp do klastra) w buckecie `<project>-<course_name>-bootstrap`.
3. Workery (`worker-join.sh`) czekają na ten plik do 10 minut i dołączają do klastra.
4. Master instaluje kolejno Postgresa, Airflow, konta analityków, JupyterHub i monitoring, po czym loguje `SETUP ZAKOŃCZONY` — na ten napis czeka `deploy.sh`.

Zależności, których nie widać w jednym pliku:

- **Konfiguracja jest zdublowana.** `master-init.sh` nie czyta `helm/` ani `k8s/`, tylko ma własne kopie w heredocach. Zmiana w `helm/jupyterhub`, `helm/monitoring` lub `k8s/` nie wpłynie na nowy klaster bez tej samej zmiany w skrypcie. `helm/airflow/values-*.yaml` używa wyłącznie `green-blue-switch.sh deploy`. Kopie już się rozjechały.
- **Zmiana `master-init.sh` nie przeinstaluje działającego klastra.** Startup script wykonuje się przy każdym starcie VM i nie jest idempotentny (`kubeadm init`, `kubectl create namespace`).
- **DAG-i żyją w `/opt/airflow/dags` na dysku mastera** (hostPath), dlatego Airflow i JupyterHub są przypięte do niego przez `nodeSelector`. `values-green/blue.yaml` nie mają tego `nodeSelector`. Bucket `dags` nie jest synchronizowany z tym katalogiem: trzyma skrypty, które DAG pobiera w trakcie działania.
- **DAG-i analityków generuje szablon `DAG_TEMPLATE` w `master-init.sh`**, a nie `dags/analityk_gcs_runner.py` (to osobny DAG admina). Logikę pobierania z GCS trzeba zmieniać w obu miejscach.
- **Lista analityków** jest w `var.analitycy` oraz na sztywno w `allowed_users` JupyterHuba.
- **Green-blue:** Service `airflow-active` (NodePort 30080) wybiera slot po etykiecie `slot`. Oba sloty dzielą jedną bazę Postgres, więc scheduler może działać tylko w aktywnym; pilnuje tego `green-blue-switch.sh`.
- **Nowy NodePort** trzeba dopisać do reguły `allow_ui` w `terraform/network.tf`.
- **Region workera** jest w `worker_regions` (`network.tf`) i `worker_config` (`vms.tf`).
- **Zmienne CI** (`vars.*`, `secrets.*` w `deploy.yml`) ustawia `scripts/setup_oidc.sh`; nową dopisz w obu miejscach i w tabeli w README.
- **Klucz SSH**: `ssh_public_key` (treść, w CI z `vars.SSH_PUBLIC_KEY`) ma pierwszeństwo; gdy jest puste, klucz jest czytany z `ssh_pub_key_path`.
- **Nowe hasło lub parametr** przechodzi przez: `.env` → `deploy.sh` (`required_vars` i `-var`) oraz `deploy.yml` (`TF_VAR_*` i lista w kroku „Sprawdzenie konfiguracji”) → `variables.tf` → metadane w `vms.tf` → odczyt w `master-init.sh`.
- **Role IAM konta VM** na poziomie projektu nadano ręcznie przez `gcloud` (blok w `vms.tf` jest zakomentowany).

## Znane niespójności

- `master-init.sh` loguje hasło Grafany wpisane na sztywno, a nie to z metadanych (`tf_grafana_admin_password`), którego faktycznie używa instalacja.
- `notebooks/airflow_helper.py` wywołuje nieistniejący DAG `analityk_run_script` i zakłada inny schemat haseł niż `master-init.sh`.
- Nic nie ustawia zmiennej Airflow `dag_bucket` ani `DAG_BUCKET` w JupyterHubie, a DAG-i i helper ich wymagają.
- `destroy.sh` nie przekazuje wymaganych zmiennych z hasłami i zakłada, że `terraform init` ze zdalnym state już wykonano.
- README odwołuje się do nieistniejących w repo `.env.example`, `Datasets/` i plików `*_presentation.md`, `*_basics.md`. Podaje też bucket `{project}-airflow-spark-dags`; faktyczna nazwa to `<project>-airflow-spark-course-dags`.
- Outputy `airflow_ui` (port 8080) i `spark_master_ui` są nieaktualne; Airflow działa na 30080, a Sparka usunięto.
- `.gitignore` ignoruje `*.json` poza `helm/` i `.claude/settings.json`; inne pliki JSON wymagają `git add -f` albo kolejnego wyjątku.

## Commity

Obowiązuje [Conventional Commits](https://www.conventionalcommits.org/en/v1.0.0/), także w tytułach PR-ów (starsza historia repo tego nie spełnia):

```
<type>(<opcjonalny scope>): <krótki opis>

<opcjonalnie: co i dlaczego>

<opcjonalna stopka, np. BREAKING CHANGE: ...>
```

- Typy: `feat`, `fix`, `docs`, `refactor`, `style`, `test`, `ci`, `build`, `chore`, `perf`, `revert`.
- Scope to obszar repo: `terraform`, `scripts`, `helm`, `k8s`, `dags`, `notebooks`.
- Opis po angielsku, w trybie rozkazującym, małą literą, bez kropki, do ok. 72 znaków.
- Zmiana łamiąca zgodność: `!` po typie/scope albo stopka `BREAKING CHANGE:`.
- Jeden commit = jedna logiczna zmiana.

Przykład: `fix(scripts): escape dollar sign in grafana log message`
