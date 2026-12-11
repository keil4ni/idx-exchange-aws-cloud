# Capstone Well-Architected Review

**Scoring key:** 1 = major weakness, 3 = adequate, 5 = strong

| Pillar | Score (1-5) | What I do well | One gap | One fix |
|---|---|---|---|---|
| **Operational Excellence** | 3 | Environment is defined in Terraform, so every push to `main` deploys through the pipeline; CloudWatch dashboards/alarms check for fails/crashes | Terraform states are stored locally and only failed deployments are detected | Move state to an S3 backend with locking |
| **Security** | 4 | OIDC role assumption; trust policy is scoped to one repo and branch; tasks and data are in private subnets | The deploy role uses `AmazonECS_FullAccess` and `AmazonEC2ContainerRegistryPowerUser`, providing more access than needed | Use a custom least-privilege policy |
| **Reliability** | 2 | ALB health checks, Fargate replaces failed tasks, subnets span multiple AZs | One task runs in a single service, one NAT Gateway, and a single-AZ RDS are utilized so one failure could mean downtime | Run 2+ tasks across multiple AZs |
| **Performance Efficiency** | 3 | Containerized app on ECS Fargate (serverless); data now pulled from a real database | `load_properties()` fetches every row on each request and filters in Python, and there's no index on `L_City` | Query RDS with `WHERE` and `LIMIT` in SQL to filter rows, and add an index on `L_City` |
| **Cost Optimization** | 2 | ECS Fargate only bills runtime | NAT Gateway, ALB, and RDS still run when idle, and there's no billing alarm | Run `terraform destroy` when idle; set an AWS Budgets alert |
| **Sustainability** | 3 | Slim base image (`python:3.12-slim`) reduces image size | Always-on capacity regardless of demand | Scale infrastructure down when not needed; add ECR lifecycle rules to delete old images |

**Summary:** Reliability and Cost are the 2 lowest pillars, so I would prioritize running multiple tasks across multiple AZs to prevent downtime, then I would create a rule so that `terraform destroy` runs when the program is idle.