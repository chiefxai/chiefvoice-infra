# Chiefvoice GCP infrastructure

This repository owns the active GCP Terraform root at `gcp/`. The target environment is project `chiefvoice-service` (project number `577933119654`), region `asia-south1`, zone `asia-south1-a`. The application and Cloud Build deploy workflow remain in [`chiefxai/chiefvoice`](https://github.com/chiefxai/chiefvoice).

The existing deployment runs the API and PostgreSQL on a Compute Engine VM in the custom-mode `chiefvoice-vpc`. This Terraform root now also provisions a parallel Cloud Run + Cloud SQL target for the separated API and frontend. Cloud Run services use a dedicated backend identity and Cloud SQL connector; Cloud Tasks queues post-call work for a separate authenticated second-generation Cloud Function. Cloud SQL enables automated backups and point-in-time recovery. Cloud Storage holds recordings and encrypted backups. Terraform outputs are the source of truth for project, region, deployment service accounts, WIF provider, service URLs, database connection name, and Cloud Build substitutions.

The retained VM and its original post-call function use the custom VPC and Direct VPC egress. The new Cloud Run API and post-call function connect to Cloud SQL through the Cloud SQL connector and do not depend on the legacy VM subnet. Keep the Cloud Run service agent's default `roles/run.serviceAgent` role intact; this configuration adds no broader network IAM grant.

The administrator reported that `chiefvoice-vpc` did not exist and the listed project subnet was `10.160.0.0/20`. The proposed `10.8.0.0/24` backend range and `10.8.1.0/26` Function range are disjoint from that reported subnet, each other, and the auto-mode subnet block. Because the target VPC was absent, it had no attached routes or peerings to inspect; the main root also declares no custom routes or peerings. Refresh live range checks before applying if the VPC has since been created, and check again before adding any future peering or route. Both subnets leave Private Google Access disabled because the Function does not require Google APIs through internal IP addresses.

Changing an existing VPC from auto to custom mode is one-way; Google preserves its existing auto-created subnets. The current Google Terraform provider treats the VM's `network_interface` block as replacement-only. If `google_compute_instance.backend` is already tracked, explicitly adding its subnet can replace the VM. Do not approve a plan showing VM replacement without a separate data-preserving migration and downtime plan.

## Safety gates before initialization

The dedicated Terraform state bucket is `gs://chiefvoice-tfstate-577933119654-8db79b617764` in `ASIA-SOUTH1`, with uniform access, public access prevention, and versioning. The original candidate name was unavailable globally. The bucket was created through `gcp/state/`; preserve that root's local `terraform.tfstate` file in the Cloud Shell checkout. The main `gcp/` backend is initialized to this bucket with prefix `chiefvoice/prod`. Check its state addresses before importing any resources.

The target project already has a WIF pool `chiefvoice-service` and provider `github`, according to the current administrator report. The provider currently has an incorrect issuer and incomplete attribute mapping. Terraform now declares these exact resource IDs with the GitHub Actions issuer and restrictive repository/branch condition. Import the existing resources into the verified Terraform state before planning; do not create duplicate pools/providers or remove the existing resources.

The previously configured remote state could not be located in the projects visible to the administrator account. Existing WIF resources must be imported into the new main state before planning. Confirm the purpose of `gs://chiefvoice-service` before importing it as the recordings/backups bucket. Terraform manages the project-specific `${project_id}_cloudbuild` source bucket in the selected region; it is private and protected from destruction. Destruction is disabled for Terraform-managed state, object, and Cloud Build source buckets.

## 1. Authenticate and inspect existing state

Run these read-only commands in Cloud Shell or an administrator workstation. They do not modify project resources or Terraform state:

```sh
gcloud auth login
gcloud auth application-default login
gcloud config set project chiefvoice-service

gcloud projects describe chiefvoice-service \
  --format='yaml(projectId,projectNumber,name,lifecycleState)'
gcloud storage buckets describe gs://chiefvoice-tfstate-577933119654-8db79b617764 \
  --format='yaml(name,location,projectNumber,uniformBucketLevelAccess,publicAccessPrevention,versioning)'
gcloud storage ls gs://chiefvoice-tfstate-577933119654-8db79b617764/chiefvoice/prod/
gcloud storage buckets describe gs://chiefvoice-service \
  --format='yaml(name,location,projectNumber,uniformBucketLevelAccess,publicAccessPrevention,versioning)'
gcloud iam workload-identity-pools describe chiefvoice-service \
  --project=chiefvoice-service --location=global --format=yaml(name,state,disabled)
gcloud iam workload-identity-pools providers describe github \
  --project=chiefvoice-service --location=global \
  --workload-identity-pool=chiefvoice-service \
  --format='yaml(name,state,disabled,oidc,attributeMapping,attributeCondition)'
gcloud iam service-accounts list --project=chiefvoice-service --format='value(email)'
gcloud iam service-accounts get-iam-policy \
  chiefvoice-github-deploy@chiefvoice-service.iam.gserviceaccount.com \
  --project=chiefvoice-service --format=yaml(bindings)
gcloud projects get-iam-policy chiefvoice-service \
  --flatten='bindings[].members' \
  --filter='bindings.members:serviceAccount:chiefvoice-github-deploy@chiefvoice-service.iam.gserviceaccount.com' \
  --format='table(bindings.role,bindings.members)'
```

Treat `PERMISSION_DENIED` as **unknown**, not as proof a bucket or state is absent. The original candidate state bucket was unavailable globally. The replacement bucket above has been created and verified in `chiefvoice-service`; use this exact name consistently in Terraform backend configuration, variables, and GitHub variables.

## 2. State bucket bootstrap and recovery

The separate `gcp/state/` Terraform root uses local state and creates only the protected state bucket and Cloud Storage API enablement. Both have already been created and are tracked in the current Cloud Shell checkout's `gcp/state/terraform.tfstate`. Preserve that file. On a fresh checkout, import the existing resources into local bootstrap state instead of applying an empty plan:

```sh
terraform -chdir=gcp/state init
terraform -chdir=gcp/state import \
  google_project_service.storage_api chiefvoice-service/storage.googleapis.com
terraform -chdir=gcp/state import \
  google_storage_bucket.terraform_state chiefvoice-tfstate-577933119654-8db79b617764
terraform -chdir=gcp/state state list
```

The bucket configuration enables uniform access, public access prevention, object versioning, `force_destroy = false`, and `prevent_destroy = true`. Do not run `terraform destroy` in this root. The main root grants the deployment service account state access only after that account exists.

## 3. Configure the main Terraform inputs and backend

After state ownership is resolved, create the local files from the examples and set the reviewed values. Keep `terraform.tfvars` and `backend.hcl` private and untracked:

```sh
cp gcp/backend.hcl.example gcp/backend.hcl
cp gcp/terraform.tfvars.example gcp/terraform.tfvars
```

The example targets `chiefvoice-service`, `asia-south1`, and the existing bucket `chiefvoice-service` for application objects. Verify that bucket’s purpose and import it if it is the bucket to retain. The example state bucket name is the verified replacement above. Configure `public_domain`, OIDC settings, trusted platform-admin subjects, Cloud Run/Cloud SQL sizing, and other required values before planning. The output sync rejects empty or malformed Cloud Build substitutions, so configure the OIDC substitution values before syncing deployment configuration.

Initialize the main backend using the created bucket and prefix `chiefvoice/prod`:

```sh
terraform -chdir=gcp init -backend-config=backend.hcl
terraform -chdir=gcp state list
```

The new remote state was initially empty. Import the verified live WIF resources and any existing buckets before planning. If another state object or unexpected addresses appear, stop and reconcile ownership before proceeding. Terraform state contains secret material, including generated credentials and secret versions; never print it, commit it, or share it.

If `gs://chiefvoice-service` is confirmed as the existing recordings/backups bucket and the main Terraform state does not already track `google_storage_bucket.objects`, import it rather than attempting to create a duplicate:

```sh
terraform -chdir=gcp import -var-file=terraform.tfvars \
  google_storage_bucket.objects chiefvoice-service
```

This changes Terraform state only. Do not run it if the bucket purpose/owner is uncertain or the resource address is already tracked.

## 4. Reconcile the existing WIF provider

The intended provider is in project `chiefvoice-service`, pool `chiefvoice-service`, provider `github`. Its issuer is `https://token.actions.githubusercontent.com`; mappings are `google.subject = assertion.sub`, `attribute.repository = assertion.repository`, and `attribute.ref = assertion.ref`. The condition permits only `chiefxai/chiefvoice` and `chiefxai/chiefvoice-infra` on `refs/heads/main`. The pool/provider IDs are immutable identifiers, so Terraform uses the reported existing IDs and protects both resources from accidental destruction.

After backend and state inspection, check whether these addresses already exist in state:

```sh
terraform -chdir=gcp state list | grep 'google_iam_workload_identity_pool'
```

If an address is absent and the live resource was verified, import it (these commands update Terraform state; they do not create/delete the GCP resource):

```sh
PROJECT_NUMBER="$(gcloud projects describe chiefvoice-service --format='value(projectNumber)')"
terraform -chdir=gcp import -var-file=terraform.tfvars \
  google_iam_workload_identity_pool.github \
  "projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/chiefvoice-service"
terraform -chdir=gcp import -var-file=terraform.tfvars \
  google_iam_workload_identity_pool_provider.github \
  "projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/chiefvoice-service/providers/github"
```

If either address is already tracked, do not import over it. Review `terraform state show` and the plan first. A project/state migration can require deliberate state moves/imports; any plan that destroys a pool, provider, service account, storage bucket, or data-bearing resource must be rejected until separately reviewed.

The WIF service-account impersonation binding is `roles/iam.workloadIdentityUser` for each repository principal in the pool. The current deploy service account has broad Terraform administration roles, including project IAM administration. Those privileges are powerful; review the plan and IAM set before approval and reduce them where the Terraform resource set permits. No service-account keys are needed.

## 5. Bootstrap using administrator ADC and review the plan

GitHub Actions cannot authenticate until the provider, service account, and impersonation binding exist. The first main-root apply therefore must be run by an administrator using ADC, after state has been verified and the existing WIF resources have been reconciled. This task has not run an apply.

```sh
terraform -chdir=gcp plan -var-file=terraform.tfvars
```

Review every action, especially replacements or deletions. The main root creates the deployment service account and WIF bindings. Apply only after the state and plan are confirmed and separately approved:

```sh
terraform -chdir=gcp apply -var-file=terraform.tfvars
```

Then retrieve the output values without printing secret data:

```sh
terraform -chdir=gcp output -raw project_id
terraform -chdir=gcp output -raw project_number
terraform -chdir=gcp output -raw region
terraform -chdir=gcp output -raw github_deploy_service_account
terraform -chdir=gcp output -raw github_infra_terraform_service_account
terraform -chdir=gcp output -raw github_workload_identity_provider
terraform -chdir=gcp output -raw cloud_build_service_account
```

The WIF output is generated from the actual project number and Terraform-managed pool/provider IDs; do not hardcode a project number or provider path in workflows.

## 6. Configure GitHub repositories

In `chiefxai/chiefvoice-infra`, configure repository Actions variables:

- `GCP_PROJECT_ID` = `chiefvoice-service`
- `GCP_REGION` = `asia-south1`
- `GCP_INFRA_TERRAFORM_SERVICE_ACCOUNT` = Terraform output `github_infra_terraform_service_account`
- `GCP_WORKLOAD_IDENTITY_PROVIDER` = Terraform output `github_workload_identity_provider`
- `GCP_TF_STATE_BUCKET` = the verified state bucket name
- `GCP_TF_STATE_PREFIX` = `chiefvoice/prod`

Configure repository secrets `GCP_TERRAFORM_TFVARS` (the reviewed Terraform variables file) and `GCP_TF_PLAN_ENCRYPTION_KEY`. In the protected `production` environment, configure required reviewers and secret `CHIEFVOICE_REPO_VARIABLES_TOKEN`, a fine-grained token limited to `chiefxai/chiefvoice` with Actions Variables write permission. Never print or commit these secrets.

The sync workflow authenticates to GCP using `GCP_INFRA_TERRAFORM_SERVICE_ACCOUNT`, then reads Terraform outputs and writes six non-secret variables to `chiefxai/chiefvoice`: `GCP_PROJECT_ID`, `GCP_REGION`, `GCP_GITHUB_DEPLOY_SERVICE_ACCOUNT`, `GCP_WORKLOAD_IDENTITY_PROVIDER`, `GCP_CLOUD_BUILD_SERVICE_ACCOUNT`, and `GCP_CLOUDBUILD_SUBSTITUTIONS_JSON`. The app deployment variable is sourced only from `github_deploy_service_account`; the Terraform service account is never sent to the app repository. The workflow validates all values before its first GitHub API write and is restricted to the infrastructure repository’s `main` branch.

## 7. Plan, apply, and deploy

After the ADC bootstrap and GitHub variable setup, use `.github/workflows/terraform-apply-gcp.yml` from `main` for routine changes. Inspect the generated plan and approve only after reviewing all resource actions. The `terraform-gcp-region.yml` workflow is a separate data-discard migration workflow; it must not be used as a shortcut for project correction. The CI workflows never replace the need to inspect the plan.

Once infrastructure applies and output sync succeeds, verify that all six app repository variables are present without printing their values. Configure the Auth0 SPA's allowed callback and web origins to include `cloud_run_console_url`; calls use the same-origin console proxy and Vobiz callbacks use `cloud_run_api_url`. Run the `Deploy to GCP` workflow in `chiefxai/chiefvoice` on `main`. It authenticates through the synced WIF provider and Terraform-generated deployment service account, then submits Cloud Build to deploy the isolated post-call function, run the Cloud SQL migration job, and update the Cloud Run API and console services. The Cloud Run database is empty until a separate data migration is performed; do not move customer traffic before that migration is planned and completed.

The Cloud Build pipeline builds API and React console images, deploys the Cloud Run-specific post-call function, runs migrations through a Cloud Run Job, and updates the API and console services. It smoke-checks health and API routes through the console proxy. Post-call transcript review uses Cloud Speech-to-Text Chirp 2 in `asia-southeast1`. The Cloud Build pipeline is the deployment path for Cloud Run.

The existing VM remains in place as a rollback target during cutover. For a manual VM connection:

```sh
gcloud compute ssh chiefvoice-backend \
  --project=chiefvoice-service --zone=asia-south1-a --tunnel-through-iap
```

## VM sizing

Legacy VM sizing uses an `e2-standard-2` VM and a 50 GB boot disk. The Cloud Run target defaults to one warm API instance, 20 maximum instances, 20 requests per instance, and a regional `db-custom-2-4096` Cloud SQL instance. Set `cloud_run_*` inputs in the reviewed variables file after estimating concurrent call load and cost; inspect the protected workflow plan before applying.

## Backup and restore

The VM API takes service-scoped PostgreSQL backups with `pg_dump`, encrypts each archive, and stores it in the private object bucket. The VM service account has object access. Check a restore only into a disposable database using `sudo chiefvoice-backup-restore-check`; never restore over production data. Cloud SQL uses automated backups and point-in-time recovery; verify its restore procedure before migrating production rows.

The GCS Terraform state includes generated secrets and rendered startup configuration. Protect its access and version history. The older `../scalable-gcp` Cloud Run/Cloud SQL design is separate from this active root.

## Cloud Run target and migration boundary

Terraform adds `chiefvoice-api` and `chiefvoice-console` Cloud Run services, a Cloud SQL instance accessed through the Cloud SQL Auth Proxy connector (with no authorized network ranges), per-service runtime identities, API-specific Secret Manager access, and a dedicated post-call Cloud Tasks queue. The console container proxies `/v1`, health, metrics, and API documentation paths to the API service, keeping browser API requests same-origin. The API service accepts public Cloud Run ingress because the console proxy and phone provider callbacks need to reach it; application routes still enforce OIDC or API-key authentication.

The backend timeout is 3600 seconds for phone media WebSockets. One warm API instance is configured by default to reduce call startup latency. Adjust `cloud_run_api_min_instances`, `cloud_run_api_max_instances`, `cloud_run_api_concurrency`, CPU, memory, and the Cloud SQL tier after reviewing expected concurrent calls and cost. The console runtime identity has no database, Secret Manager, or Vertex permissions.

The Cloud Run database is a new database. Terraform does not copy production rows from the VM PostgreSQL instance. Keep the old VM and its original post-call function/queue during this rollout. Before directing customer traffic at the new services, plan and execute a reviewed PostgreSQL migration, verify recordings and call data, and decide how to drain outstanding tasks. The new function and task queue use `*-cloudrun` names so they do not take over the VM workload during staging. Do not remove VM resources until cutover and rollback windows have closed.

Cloud Run URLs are exposed as the `cloud_run_api_url` and `cloud_run_console_url` outputs. Configure the Auth0 SPA callback and allowed web origins with the console URL, and use the API URL for Vobiz callbacks until a custom-domain load balancer/domain mapping is configured. The current Terraform does not move the existing DNS record or provision a custom-domain HTTPS load balancer. Cloud Build deploys the API and console images, deploys the isolated post-call function, runs an Alembic Cloud Run Job against Cloud SQL, then updates both services and smoke-checks the console proxy.

The infra Actions workflow and Workload Identity condition intentionally permit stateful applies only from `main`; `feature/pipeline` can be reviewed and CI-validated but must be merged before using the protected Terraform apply workflow. No infrastructure plan or apply was run for this change.
