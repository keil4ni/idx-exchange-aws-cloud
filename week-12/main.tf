
provider "aws" {
  region = "us-east-1"
}

terraform {
  # change 1: move tfstate to S3 for state locking
  backend "s3" {
    bucket = "idx-capstone-tfstate-keilani"
    key    = "week-12/terraform.tfstate"
    region = "us-east-1"
    use_lockfile = true
  }
}

# network: wk8-9 VPC
module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "5.8.1"

  name = "training-vpc-tf"
  cidr = "10.1.0.0/16"

  azs             = ["us-east-1a", "us-east-1b"]
  public_subnets  = ["10.1.1.0/24", "10.1.2.0/24"]
  private_subnets = ["10.1.101.0/24", "10.1.102.0/24"]

  enable_nat_gateway = true
  single_nat_gateway = true
}

resource "aws_ecr_repository" "property_api" {
  name                 = "property-api"
  image_tag_mutability = "MUTABLE" # pipeline re-pushes the :latest tag
  force_delete         = true      # allows `terraform destroy` to remove repo even if it holds images
}

# create ecr lifecycle policy to delete old images
resource "aws_ecr_lifecycle_policy" "property_api" {
    repository = aws_ecr_repository.property_api.name
    
    policy = jsonencode({
        rules = [
        {
            rulePriority = 1
            description  = "Only keep 3 most recent images"
            selection    = {
              tagStatus     = "any"
              countType     = "imageCountMoreThan"
              countNumber   = 3
            }
            action       = {
              type = "expire"
            }
        }
        ]
    })
    }

# change 2: custom least-privilege IAM role to push to only 1 repo and update 1 svc
resource "aws_security_group" "alb" {
  name        = "property-alb-sg"
  description = "Allow HTTP traffic to ALB"
  vpc_id      = module.vpc.vpc_id

  ingress {
    description = "Allow HTTP traffic from anywhere"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    description = "Allow outbound traffic"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# add security group to allow traffic from ALb to ECS task
resource "aws_security_group" "ecs_tasks" {
  name        = "property-api-sg"
  description = "Allow ECS task traffic from ALB only"
  vpc_id      = module.vpc.vpc_id

  ingress {
    description = "Allow HTTP API traffic"
    from_port   = 8080
    to_port     = 8080
    protocol    = "tcp"
    security_groups = [aws_security_group.alb.id] # allow traffic from ALB only
  }

  egress {
    description = "Allow outbound traffic"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_security_group" "rds" {
  name        = "property-rds-sg"
  description = "Allow RDS traffic from ECS tasks only"
  vpc_id      = module.vpc.vpc_id

  ingress {
    description = "Allow MySQL traffic from ECS tasks only"
    from_port   = 3306
    to_port     = 3306
    protocol    = "tcp"
    security_groups = [aws_security_group.ecs_tasks.id] # allow traffic from ECS tasks only
  }
}

# change 3: create alb's in public subnets and point to ECS tasks in private subnets
resource "aws_lb" "property_api" {
  name               = "property-api-alb"
  load_balancer_type = "application"
  security_groups    = [aws_security_group.alb.id]
  subnets            = module.vpc.public_subnets
}

resource "aws_lb_target_group" "property_api" {
  name     = "property-api-tg"
  port     = 8080
  protocol = "HTTP"
  vpc_id   = module.vpc.vpc_id
  target_type = "ip" # needed for ecs tasks

  health_check {
    path                = "/health"
    matcher             = "200"
    interval            = 30
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }
}

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.property_api.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.property_api.arn
  }
}

# change 4: single-AZ RDS in priv subnet and move RDS password to secrets manager
resource "aws_db_subnet_group" "main" {
  name       = "property-api-db-subnets"
  subnet_ids = module.vpc.private_subnets
}

variable "seed_snapshot_identifier" {
  description = "Manual snapshot to restore the database from on a fresh build"
  type        = string
  default     = null
}

resource "aws_db_instance" "main" {
  identifier              = "property-api-db"
  allocated_storage       = 20
  engine                  = "mysql"
  engine_version          = "8.0"
  instance_class          = "db.t3.micro"
  storage_encrypted       = true

  db_name                 = "propertydb"
  username                = "admin"

  # creates master password and secrets manager so it's not stored in any tf state files
  manage_master_user_password = true

  db_subnet_group_name    = aws_db_subnet_group.main.name
  vpc_security_group_ids  = [aws_security_group.rds.id]
  publicly_accessible     = false
  multi_az                = false

  # automated backups (PITR)
  backup_retention_period = 1

  skip_final_snapshot     = true
  deletion_protection     = false

  # snapshot_identifier = local.seed_snapshot

  # lifecycle {
  #   ignore_changes = [snapshot_identifier]
  # }
}

# ecs cluster & task definition
resource "aws_ecs_cluster" "training" {
  name = "training-cluster"
}

# create cloudwatch log group for ecs tasks
resource "aws_cloudwatch_log_group" "property-api" {
  name              = "/ecs/property-api"
  retention_in_days = 7
}

resource "aws_iam_role" "ecs_execution" {
  name = "ecs-task-execution-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action = "sts:AssumeRole"
      Effect = "Allow"
      Principal = {
        Service = "ecs-tasks.amazonaws.com"
      }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "ecs_execution" {
  role = aws_iam_role.ecs_execution.name

  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

# retrieve database password when starting ecs task
resource "aws_iam_role_policy" "ecs_execution_secrets" {
  name = "read-db-secret"
  role = aws_iam_role.ecs_execution.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "secretsmanager:GetSecretValue"
        ]
        Resource = aws_db_instance.main.master_user_secret[0].secret_arn
      }
    ]
  })
}

resource "aws_ecs_task_definition" "property_api" {
  family                   = "property-api"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = "256"
  memory                   = "512"

  execution_role_arn = aws_iam_role.ecs_execution.arn

  container_definitions = jsonencode([{
    name      = "property-api"
    image     = "${aws_ecr_repository.property_api.repository_url}:latest"
    essential = true

    portMappings = [{
      containerPort = 8080
      hostPort      = 8080
    }]

    environment = [
      {
        name  = "DB_HOST"
        value = aws_db_instance.main.address
      },
      {
        name  = "DB_NAME"
        value = aws_db_instance.main.db_name
      },
      {
        name  = "DB_USER"
        value = aws_db_instance.main.username
      }
    ]

    # secret is pulled from secrets manager since it's not stored in task definition
    secrets = [
      {
        name      = "DB_PASSWORD"
        valueFrom = "${aws_db_instance.main.master_user_secret[0].secret_arn}:password::"
      }
    ]

    logConfiguration = {
      logDriver = "awslogs"
      options = {
        awslogs-group         = aws_cloudwatch_log_group.property-api.name
        awslogs-region        = "us-east-1"
        awslogs-stream-prefix = "ecs"
      }
    }

  }])
}

resource "aws_ecs_service" "property_api" {
  name            = "property-api-service"
  cluster         = aws_ecs_cluster.training.id
  task_definition = aws_ecs_task_definition.property_api.arn
  desired_count   = 2 # change 5: increase desired count to 2 for high availability
  launch_type     = "FARGATE"

  network_configuration {
    subnets          = module.vpc.private_subnets # change 6: move ecs tasks to private subnets
    security_groups  = [aws_security_group.ecs_tasks.id] # add security groups
    assign_public_ip = false # uses nat gateway for internet access
    }

  load_balancer {
    target_group_arn = aws_lb_target_group.property_api.arn
    container_name   = "property-api"
    container_port   = 8080
  }

  depends_on = [aws_lb_listener.http]
}

# ci/cd pipeline
data "aws_caller_identity" "current" {}

data "aws_iam_openid_connect_provider" "github" {
  url = "https://token.actions.githubusercontent.com"
}

resource "aws_iam_role" "github_deploy" {
  name = "github-deploy-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Principal = {
        Federated = data.aws_iam_openid_connect_provider.github.arn
      }
      Action = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com",
          "token.actions.githubusercontent.com:sub" = "repo:keil4ni@97659645/idx-exchange-aws-cloud@1376752692:ref:refs/heads/main"
        }
      }
    }]
  })
}

resource "aws_iam_role_policy" "github_deploy" {
  name = "push-to-ecr-and-update-service"
  role = aws_iam_role.github_deploy.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ECRLogin"
        Effect   = "Allow"
        Action   = [
          "ecr:GetAuthorizationToken"
        ]
        Resource = "*"
      },
      {
        Sid      = "PushToOneRepo"
        Effect   = "Allow"
        Action   = [
          "ecr:BatchCheckLayerAvailability",
          "ecr:BatchGetImage",
          "ecr:GetDownloadUrlForLayer",
          "ecr:InitiateLayerUpload",
          "ecr:UploadLayerPart",
          "ecr:CompleteLayerUpload",
          "ecr:PutImage"
        ]
        Resource = aws_ecr_repository.property_api.arn
      },
      {
        Sid      = "UpdateECSService"
        Effect   = "Allow"
        Action   = [
          "ecs:UpdateService"
        ]
        Resource = "arn:aws:ecs:us-east-1:${data.aws_caller_identity.current.account_id}:service/${aws_ecs_cluster.training.name}/${aws_ecs_service.property_api.name}"
      }
    ]
  })
}

# observability: cloudwatch dashboard for ecs service and rds instance
variable "alert_email" {
  description = "Email address that receives alarm notifications"
  type        = string
  # set it in terraform.tfvars:  alert_email = "you@example.com"
}

resource "aws_sns_topic" "alerts" {
  name = "training-alerts"
}

# Terraform creates subscription, & AWS emails confirmation link
# it should say "Pending confirmation" until you confirm
resource "aws_sns_topic_subscription" "email" {
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

resource "aws_cloudwatch_dashboard" "training" {
  dashboard_name = "training-dashboard"

  dashboard_body = jsonencode({
    widgets = [
      {
        type   = "metric"
        x      = 0
        y      = 0
        width  = 12
        height = 6
        properties = {
          title  = "ECS CPU Utilization"
          region = "us-east-1"
          period = 60
          stat   = "Average"
          metrics = [
            ["AWS/ECS", "CPUUtilization",
              "ClusterName", aws_ecs_cluster.training.name,
            "ServiceName", aws_ecs_service.property_api.name]
          ]
        }
      },
      {
        type   = "metric"
        x      = 12
        y      = 0
        width  = 12
        height = 6
        properties = {
          title  = "ECS Memory Utilization"
          region = "us-east-1"
          period = 60
          stat   = "Average"
          metrics = [
            ["AWS/ECS", "MemoryUtilization",
              "ClusterName", aws_ecs_cluster.training.name,
            "ServiceName", aws_ecs_service.property_api.name]
          ]
        }
      },
      {
        # useful for DR/backup demos: shows tasks dropping out and coming back
        type   = "metric"
        x      = 0
        y      = 6
        width  = 12
        height = 6
        properties = {
          title  = "Healthy tasks behind the ALB"
          region = "us-east-1"
          period = 60
          stat   = "Minimum"
          metrics = [
            ["AWS/ApplicationELB", "HealthyHostCount",
              "TargetGroup", aws_lb_target_group.property_api.arn_suffix,
            "LoadBalancer", aws_lb.property_api.arn_suffix]
          ]
        }
      }
    ]
  })
}

resource "aws_cloudwatch_metric_alarm" "high_cpu" {
  alarm_name          = "high-cpu-property-api"
  alarm_description   = "Average ECS CPU above 70% for 2 minutes"
  namespace           = "AWS/ECS"
  metric_name         = "CPUUtilization"
  statistic           = "Average"
  period              = 60
  evaluation_periods  = 2
  threshold           = 70
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  dimensions = {
    ClusterName = aws_ecs_cluster.training.name
    ServiceName = aws_ecs_service.property_api.name
  }

  alarm_actions = [aws_sns_topic.alerts.arn]
  ok_actions    = [aws_sns_topic.alerts.arn]
}

# helpful outputs for testing and debugging
output "alb_dns_name" {
  value = aws_lb.property_api.dns_name
}

output "db_endpoint" {
  value = aws_db_instance.main.address
}

output "db_secret_arn" {
  value = aws_db_instance.main.master_user_secret[0].secret_arn
}