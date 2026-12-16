# AWS Architecture Report

## Week 1-11 Services

| Week # | Services built |
| ------ | -------------- |
| 1      | IAM MFA <br> Budget alert |
| 2      | Least-privilege S3 policy <br> IAM access analyzer |
| 3      | EC2 instance, EBS snapshot |
| 4      | S3 bucket with lifecycle policy <br> RDS MySQL instance <br> DynamoDB table |
| 5      | Custom VPC <br> Bastion host pattern |
| 6      | ASG (Auto-scaling groups) <br> ALB (Application load balancer)|
| 7      | API Gateway → Lambda → DynamoDB <br> SQS with dead-letter queue |
| 8      | VPC via Terraform |
| 9      | ECS Fargate via Terraform |
| 10     | GitHub Actions → AWS via OIDC |
| 11     | CloudWatch dashboard and alarms |

### Services to consolidate/replace

For the project, the following services will be consolidated:

- Week 8 Terraform VPC
- Week 6 ALB retargeted to Week 9's ECS Fargate
- Week 4 RDS MySQL table
- Week 10 CI/CD pipeline
- Week 11 CloudWatch dashboard & alarm

However, we will also make adjustments to some of the above services to address efficiency and security concerns, as well as adjustments to the services mentioned in [Week 11's well-architected review](..\week-11\well-architected-review.md):

| Change # | Service | Replaced with... | Why? | Pillar alignment |
| -------- | ------- | ---------------- | ---- | ---------------- |
| 1 | Local Terraform state | S3 backend with state locking | States are shared and recoverable if laptop is lost | Operational Excellence |
| 2 | Week 10 deploy role | Custom least-privilege policy defined in Terraform | Allow role to only push to 1 ECR repo and update 1 service | Security |
| 3 | Week 3 EC2/Week 6 ASG | ECS Fargate: runs 2+ tasks across 2 AZs | Serverless and reduces task downtime | Reliability |
| 4 | Week 4 hand-typed RDS password | Terraform-defined RDS with password in Secrets Manager, pulled at runtime | Avoid keeping credentials in code, variables, or task definition | Security |
| 5 | Week 4 RDS without backup testing | Automated backups with snapshot and restore drill | Proves data recovery | Reliability |
| 6 | ``load_properties()`` reads sample CSV | ``load_properties()`` queries RDS data | Pulls real data | Performance efficiency |
| 7 | Old ECR images are kept | ECR lifecycle rule that keeps most recent image | Less storage and waste | Sustainability |

To address the cost-optimization gap in the well-architected review, ``terraform destroy`` will always be manually run when the program is not being used to avoid idle costs coming from the NAT Gateway, ALB, and RDS.

## Final-state Diagram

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