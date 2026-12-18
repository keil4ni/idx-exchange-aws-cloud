# PropertyLite on AWS
PropertyLite is a small Flask API that serves property listings. This repo deploys it as a production-style system on AWS, and the entire environment is defined in Terraform where a push to ``main`` turns code into production.

- Architecture diagram
```mermaid
flowchart TB
    dev["Developer"] -->|"git push to main"| gha["GitHub Actions"]
    gha -->|"OIDC token"| role["IAM deploy role<br/>least privilege"]
    gha -->|"docker push"| ecr["ECR: property-api"]
    gha -->|"update-service"| ecs

    users["Internet users"] -->|"HTTP 80"| alb

    subgraph vpc["VPC (Terraform)"]
        subgraph pub["Public subnets: AZ-a and AZ-b"]
            alb["Application Load Balancer<br/>health check: /health"]
            nat["NAT Gateway"]
        end
        subgraph priv["Private subnets: AZ-a and AZ-b"]
            ecs["ECS Fargate service<br/>2+ tasks, port 8080"]
            rds[("RDS MySQL<br/>single-AZ, rets_property sanitized")]
        end
    end

    alb -->|"forward to target group"| ecs
    ecs -->|"3306"| rds
    ecs -.->|"outbound traffic"| nat
    nat -.-> ecr
    nat -.-> sm

    sm["Secrets Manager<br/>RDS master password"] -->|"injected at runtime"| ecs

    rds -->|"snapshot and restore drill"| snap["RDS snapshots"]

    ecs -->|"metrics and logs"| cw["CloudWatch<br/>dashboard and alarm"]
    cw -->|"ALARM"| sns["SNS topic"]
    sns --> email["Email alert"]

    tf["Terraform<br/>S3 backend with locking"] -.->|"defines everything"| vpc
```
- Walkthrough video: [YouTube link](https://www.youtube.com/watch?v=9wr1iz164MM)
- Depth items chosen from handbook: secrets management (73) and backup and restore drill (74)

## What gets deployed

| Layer | Resources |
| ----- | --------- |
| Network | VPC `10.1.0.0/16`, 2 public and 2 private subnets across 2 AZs, internet gateway, 1 NAT Gateway |
| Compute | ECS Fargate cluster and service (2 tasks, private subnets, no public IPs) behind an internet-facing Application Load Balancer (ALB) |
| Data | RDS MySQL 8.0 (single-AZ, private, encrypted) with the master password managed in Secrets Manager |
| Delivery | GitHub Actions workflow that assumes a least-privilege IAM role through OIDC (no stored AWS keys), pushes to ECR, and redeploys ECS |
| Observability | CloudWatch dashboard, CPU alarm, SNS topic with an email subscription, 7-day log group |
| Housekeeping | ECR lifecycle rule (keeps the newest 3 images), S3 remote state with locking |

Traffic path: internet → ALB (port 80, public subnets) → ECS tasks (port 8080, private subnets) → RDS (port 3306, private subnets). Each security group only accepts traffic from the one before it.

## Prerequisites

- An AWS account and the AWS CLI configured (`aws sts get-caller-identity` works)
- Terraform 1.10 or newer (`terraform -version`)
- Git, and a GitHub repo with Actions enabled
- Docker (only needed for the fallback manual image push)
- PowerShell (the commands below use PowerShell syntax)
- `rets_property` SQL table, kept on your laptop and **never committed**. Never import the raw export since it contains confidential data

## Repository layout

```
.github/workflows/deploy.yml   CI/CD pipeline (must be at the repo root)
propertylite/                  app.py, Dockerfile, requirements.txt
week-12/
  main.tf                      network, ALB, ECS, RDS, IAM, ECR, SNS, CW dashboard, alarm
  verify.ps1                   health checks for every service
  README.md                    this file
```

## One-time setup (never torn down)

1. **State bucket.** Terraform cannot create the bucket that stores its own state, so create it once:
   ```powershell
   aws s3api create-bucket --bucket idx-capstone-tfstate-<your-name> --region us-east-1
   aws s3api put-bucket-versioning --bucket idx-capstone-tfstate-<your-name> --versioning-configuration Status=Enabled
   aws s3api put-public-access-block --bucket idx-capstone-tfstate-<your-name> --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
   ```
2. **GitHub OIDC provider.** Add `https://token.actions.githubusercontent.com` (audience `sts.amazonaws.com`) under IAM → Identity providers. Only one is allowed per account, so Terraform reads it instead of creating it.
3. **Budget alert.** Create a zero-spend or monthly budget through the AWS console.
    - “Budgets” → Billing and Cost Management → Budgets → Create budget → "Zero spend budget"
4. **Alert email.** Terraform reads the address from an environment variable:
   ```powershell
   $env:TF_VAR_alert_email = "you@example.com"
   ```

## Deploy

### 1. Create the infrastructure (about 10 to 15 minutes)

```powershell
cd week-12
terraform init
terraform plan
terraform apply
```

Read the plan before typing `yes`. You should be able to see that 42 resources are planned to be added. It is expected that ECS tasks cannot start yet because the new ECR repository is empty. Be sure to click the SNS confirmation link in your email, or alerts will not be delivered.

### 2. Ship code through pipeline

Push a commit to `main`, or start the workflow manually from **Actions → Deploy PropertyLite to ECS → Run workflow**. The pipeline logs in with OIDC, builds the image, pushes it to ECR, and forces a new ECS deployment. Wait for a green run, then confirm:

```powershell
aws ecs describe-services --cluster training-cluster --services property-api-service --query "services[0].[runningCount,desiredCount]"
curl http://$(terraform output -raw alb_dns_name)/health
```

Expect to see `2` and `2`, and `{"status":"ok","version":"2.0"}`.

Fallback if the pipeline is broken: from the `propertylite` folder, run the following and then force a new deployment with `aws ecs update-service --cluster training-cluster --service property-api-service --force-new-deployment`.

```powershell
$password = aws ecr get-login-password --region us-east-1
docker login --username AWS --password $password <account-id>.dkr.ecr.us-east-1.amazonaws.com
docker build -t property-api .
docker tag property-api:latest <account-id>.dkr.ecr.us-east-1.amazonaws.com/property-api:latest
docker push <account-id>.dkr.ecr.us-east-1.amazonaws.com/property-api:latest
```

### 3. Load the data

RDS is in a private subnet, so you need a temporary EC2 instance inside the VPC to run the import. Afterwards, you save a snapshot of the database so that later rebuilds restore it from the snapshot without needing to manually load the data again.

The options below are manual on purpose. You may choose one to follow. They are temporary and live outside Terraform, which means you must remove it before running ``terraform destroy``.
 
#### Option 1: AWS CloudShell in your VPC (no EC2 instance)
 
1. In the console (us-east-1), open **CloudShell** from the top bar, then use the **+** or **Actions** menu to choose **Create VPC environment**. Use name `db-load`, VPC `training-vpc-tf`, one of the **private** subnets (`training-vpc-tf-private-us-east-1a`), and the security group `property-api-sg`. The security group is already allowed into the database on port 3306, so you do not add any rule. Keep in mind that menu labels can differ slightly between console versions.
2. File upload is not available in VPC environments, so upload the data to your S3 bucket. On your laptop, run the following command:
   ```powershell
   aws s3 cp sanitized_rets_property.sql s3://idx-capstone-tfstate-<your-name>/data-load/
   ```
   Then, in the CloudShell terminal (it uses your console login's permissions, and reaches S3 through the NAT Gateway):
   ```bash
   aws s3 cp s3://idx-capstone-tfstate-<your-name>/data-load/sanitized_rets_property.sql .
   ```
   If that command hangs, the subnet has no route to the internet. Check that you chose a private subnet whose route table sends `0.0.0.0/0` to the NAT Gateway.
3. Run the load. Take the endpoint and secret ARN from `terraform output db_endpoint` and `terraform output db_secret_arn`:
   ```bash
   sudo dnf install -y mariadb105
   set +H
   export MYSQL_PWD=$(aws secretsmanager get-secret-value --secret-id <secret-arn> --query SecretString --output text | python3 -c "import sys,json; print(json.load(sys.stdin)['password'])")
   mysql -h <db-endpoint> -u admin propertydb < sanitized_rets_property.sql
   mysql -h <db-endpoint> -u admin propertydb -e "SHOW INDEX FROM rets_property; SELECT COUNT(*) FROM rets_property;"
   ```
   The password is read straight from Secrets Manager, so it never appears on screen.
   - `set +H` turns off bash history expansion. The secret's name contains `!` (RDS-managed secrets are named `rds!db-...`), and without it bash fails with `event not found`. Run it first in every new CloudShell session.
   - A dump made with `mysqldump` already contains the `idx_city` index, so `SHOW INDEX` should list it. If it does not, replace the content inside the double quotations with `CREATE INDEX idx_city ON rets_property (L_City);`. Even if the index already exists, it's okay if it fails saying `Duplicate key name`.

4. Keep the environment open if you are about to run the backup drill. When you are finished, choose **Actions → Delete environment**. It holds a network interface in your VPC, so delete it before `terraform destroy`.
 
<!-- #### Option 2: temporary EC2 instance with EC2 Instance Connect
 
Use this if CloudShell VPC environments are not available to you. You connect through a terminal in your browser (no SSH key or `scp`) and download the data with a pre-signed S3 link.
 
**A. Upload the data and create a download link** (on your laptop):
 
```powershell
aws s3 cp sanitized_rets_property.sql s3://idx-capstone-tfstate-<your-name>/data-load/
aws s3 presign s3://idx-capstone-tfstate-<your-name>/data-load/sanitized_rets_property.sql --expires-in 3600
```
 
Keep the long URL that the second command prints. It works for one hour.
 
**B. Create a security group for the instance** (console: **EC2 → Security Groups → Create security group**):
 
- Name: `db-admin-temp-sg`
- VPC: `training-vpc-tf` (not the default VPC)
- Inbound rule: type **SSH**, port 22, source **Custom** `18.206.107.24/29`. This is the address range EC2 Instance Connect uses in us-east-1. You can confirm it with:
  ```powershell
  (Invoke-RestMethod https://ip-ranges.amazonaws.com/ip-ranges.json).prefixes | Where-Object { $_.service -eq "EC2_INSTANCE_CONNECT" -and $_.region -eq "us-east-1" }
  ```
- Leave the default outbound rule (all traffic).
 
**C. Let the instance reach the database.** Open the security group `property-rds-sg`, choose **Edit inbound rules → Add rule**, and set type **MySQL/Aurora** (port 3306) with the source set to the security group `db-admin-temp-sg`. Pick the group itself, not an IP address.
 
**D. Launch the instance into a public subnet** (**EC2 → Launch instance**):
 
1. **Name:** `db-admin-temp`
2. **AMI:** Amazon Linux 2023
3. **Instance type:** `t3.micro`
4. **Key pair:** choose **Proceed without a key pair**. Instance Connect does not need one.
5. **Network settings → Edit:**
   - **VPC:** `training-vpc-tf` (CIDR `10.1.0.0/16`). The default is a different VPC, and an instance there cannot reach your database.
   - **Subnet:** one named `training-vpc-tf-public-us-east-1a` or `...-1b`. To be sure it is public, check that its route table has a `0.0.0.0/0` route to an internet gateway (**VPC → Subnets → select it → Route table**).
   - **Auto-assign public IP:** **Enable**.
   - **Firewall:** **Select existing security group**, then choose `db-admin-temp-sg`.
6. Leave storage and advanced settings at their defaults, then choose **Launch instance**.
7. Wait until the instance state is **Running** and the status checks show **2/2 passed**.
 
The instance needs a public subnet and a public IP so that Instance Connect can reach it and it can download the data.
 
**E. Connect.** Select the instance, choose **Connect → EC2 Instance Connect**, leave the username as `ec2-user`, and choose **Connect**. A terminal opens in your browser.
 
**F. Download the data and load it** (in that terminal). Get the endpoint with `terraform output db_endpoint`. Paste the pre-signed URL in double quotes, because it contains `&` characters:
 
```bash
sudo dnf install -y mariadb105
curl -o sanitized_rets_property.sql "<pre-signed-url>"
mysql -h <db-endpoint> -u admin -p propertydb < sanitized_rets_property.sql
mysql -h <db-endpoint> -u admin -p propertydb -e "SHOW INDEX FROM rets_property; SELECT COUNT(*) FROM rets_property;"
```
 
`mysql -p` prompts for the password. To read it, run this on your laptop (it prints the password, so do not run it while recording):
 
```powershell
aws secretsmanager get-secret-value --secret-id $(terraform output -raw db_secret_arn) --query SecretString --output text
```
 
Use the value of `password` from the JSON it prints.
 
**G. Check the API:** `curl "http://$(terraform output -raw alb_dns_name)/properties?city=Sacramento"`
 
**H. Clean up.** Keep the instance until the backup drill is done if you need SQL access. When you finish, in this order:
 
1. Delete the data: `aws s3 rm s3://idx-capstone-tfstate-<your-name>/data-load/ --recursive`
2. Terminate the instance and wait until it shows **Terminated**.
3. Remove the 3306 rule that references `db-admin-temp-sg` from `property-rds-sg`.
4. Delete the security group `db-admin-temp-sg`.
  -->
### 4. Save the seed snapshot (once)
 
After the data is loaded and the index exists, take a manual snapshot. It is the saved copy of your data that later rebuilds restore from.
 
```powershell
aws rds create-db-snapshot --db-instance-identifier property-api-db --db-snapshot-identifier property-api-seed
aws rds wait db-snapshot-available --db-snapshot-identifier property-api-seed
```
 
Then add this line to `week-12/terraform.tfvars`:
 
```hcl
seed_snapshot_identifier = "property-api-seed"
```
 
If you do not have a ``week-12/terraform.tfvars`` file, use this line:

```bash
terraform apply -var="seed_snapshot_identifier=property-api-seed"
```

Manual snapshots are kept when the database is deleted, so the snapshot survives `terraform destroy`. Take it only after the data is sanitized, loaded, and indexed. If you change the data later, take a new snapshot under a new name and update the value.

## Verify

```powershell
.\verify.ps1
```

The script checks that all services are running as expected, and prints `[PASS]` or `[FAIL]` for each. Failures you can expect early on:

- Data checks fail until the data is loaded.
- Point-in-time restore (PITR) takes about 5 minutes to appear after the database is created.
- The SNS check fails until the confirmation email link is clicked.

## Teardown

Run this at the end of every work session since the NAT Gateway, ALB, RDS, and Fargate tasks bill hourly.
 
1. **Remove anything created outside Terraform.** Resources that Terraform does not know about can block `terraform destroy` with a dependency error, most often when the VPC cannot be deleted.
   - Terminate the temporary data-loading instance and wait until it shows **Terminated**. Its network interface blocks the VPC from being deleted.
   - Remove the 3306 rule that references `db-admin-temp-sg` from `property-rds-sg`, then delete `db-admin-temp-sg`.
   - Delete any restored RDS instance from the backup drill. It uses the project's subnet group and security group, so leaving it makes the destroy fail:
     ```powershell
     aws rds delete-db-instance --db-instance-identifier property-api-db-restored --skip-final-snapshot
     ```
   - Delete manual snapshots you no longer need, such as the pre-drill snapshot. **Keep `property-api-seed`**, because rebuilds restore from it.
   - Delete the data if it is still in S3: `aws s3 rm s3://idx-capstone-tfstate-<your-name>/data-load/ --recursive`
2. **Destroy the environment** (about 10 minutes):
   ```powershell
   cd week-12
   terraform destroy
   ```
   The database is deleted without a final snapshot and the ECR repository is deleted along with its images. Save anything you need first.
3. **Confirm nothing is still billing.** Every list should be empty, except the manual snapshot list, which should show only `property-api-seed`:
   ```powershell
   aws ecs list-clusters
   aws rds describe-db-instances --query "DBInstances[].DBInstanceIdentifier"
   aws elbv2 describe-load-balancers --query "LoadBalancers[].LoadBalancerName"
   aws ec2 describe-nat-gateways --filter Name=state,Values=available --query "NatGateways[].NatGatewayId"
   aws ec2 describe-addresses --query "Addresses[].PublicIp"
   aws rds describe-db-snapshots --snapshot-type manual --query "DBSnapshots[].DBSnapshotIdentifier"
   ```
4. **What intentionally stays:** the Terraform state bucket, the GitHub OIDC provider, the budget alert, and the `property-api-seed` snapshot (a few cents a month).
5. Save a screenshot of the Billing dashboard in this folder as `billing-screenshot.png`.
 
## Rebuild from scratch
 
Repeat Deploy steps 1 to 3. Things that are easy to forget:
 
- Confirm the SNS email again since each rebuild creates a new, unconfirmed subscription.
- Make sure `seed_snapshot_identifier = "property-api-seed"` is set in `terraform.tfvars` before `terraform apply`. The new database restores from the snapshot with the data and the `L_City` index already in it, so you won't have to manually load the data again through the console.
- The ECR repository is new and empty, so run the pipeline after `terraform apply`. Do not push to `main` while the environment is destroyed, because the run fails.
 
## Depth items
 
- **Secrets management (73):** RDS creates and stores the master password in Secrets Manager (`manage_master_user_password`). ECS injects it into the container at start-up as `DB_PASSWORD`. The password never appears in the code, Terraform variables, the Terraform state, or the task definition. The task execution role can read only that one secret.
- **Backup and restore drill (74):** Automated backups are enabled with point-in-time restore. The drill (run while the temporary instance from Deploy step 3 is still up, for SQL access) takes a manual snapshot, deletes a row, restores into a new instance, and verifies the row is back. Measured times are recorded in `backup-restore-drill.md`.
 
## Cost
 
Rough estimate in us-east-1, with everything running: about $0.10 to $0.15 per hour, or around $3 per day. The NAT Gateway, ALB, RDS, and two Fargate tasks are the main parts. Prices change, so check the AWS pricing pages and Cost Explorer for your real numbers.
 
## Design decisions and accepted risks
 
- **Single-AZ RDS.** Multi-AZ would roughly double the database cost. Recovery relies on automated backups and a tested snapshot restore instead of an automatic standby.
- **Single NAT Gateway.** One NAT Gateway is a single point of failure for outbound traffic from the private subnets. Add one per AZ if budget allows.
- **1-day backup retention.** This is the free-tier limit on this account. Raise it to 7 days or more on a paid plan.
- **Data lives in a snapshot, not in Terraform.** The infrastructure is rebuilt from code, and the database contents are restored from a manual snapshot taken once after the sanitized data was loaded. The snapshot is kept outside Terraform, like the state bucket. Terraform ignores later changes to `snapshot_identifier`, so setting it never replaces a running database.
- **HTTP only.** The ALB listens on port 80. Production would add an ACM certificate and an HTTPS listener.
- **Local fallback is not allowed.** If the database is unreachable, the API returns a 503 and does not fall back to a CSV file.
- **`/health` skips the database.** A database outage should not make the ALB restart healthy tasks.
 
## Troubleshooting
 
| Symptom | Likely cause and fix |
|---|---|
| `CannotPullContainerError ... not found` | ECR is empty. Run the pipeline, or push the image manually, then force a new deployment. |
| `ResourceInitializationError` when a task starts | The task cannot read the secret. Check the execution role's secret policy and the `valueFrom` ARN. |
| `503 database unavailable` from `/properties` | The data is not loaded, or the app cannot reach MySQL. Read `aws logs tail /ecs/property-api --since 15m`. |
| `Not authorized to perform sts:AssumeRoleWithWebIdentity` | Compare the token's real `sub` claim with the trust policy. Newer repos embed owner and repo IDs in `sub`. Print the claims in a temporary workflow step. |
| `FreeTierRestrictionError` on RDS | Lower `backup_retention_period` to 1. |
| `MalformedPolicyDocument: Statement IDs must be alpha-numeric` | A `Sid` contains a hyphen or underscore. Use letters and numbers only. |
| `terraform destroy` fails with a dependency violation | A hand-made resource is still attached to the VPC or a security group. Find it with `aws ec2 describe-network-interfaces --filters Name=vpc-id,Values=<vpc-id> --query "NetworkInterfaces[].[NetworkInterfaceId,Description,Attachment.InstanceId]"`, remove it, and run `terraform destroy` again. It continues where it stopped. |
| `docker login` returns 400 Bad Request | Store the token in a variable (`$password = aws ecr get-login-password ...`) instead of piping it. |
| Docker build says `Dockerfile` not found | You are not in the `propertylite` folder. |
| EC2 Instance Connect times out or says it cannot connect | The instance has no public IP, is in a private subnet, or the security group lacks the SSH rule for `18.206.107.24/29`. Check all three. |
| `curl` of the pre-signed URL returns 403 | The link expired (it lasts one hour) or was pasted without quotes. Generate a new one with `aws s3 presign`. |
| `mysql` hangs, then times out | The instance is in the wrong VPC, or `property-rds-sg` has no rule allowing 3306 from `db-admin-temp-sg`. |
| `mysql: command not found` on the instance | Run `sudo dnf install -y mariadb105`. |