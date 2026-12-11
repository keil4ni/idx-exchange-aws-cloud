
provider "aws" {
  region = "us-east-1"
}

# move tfstate to S3 for state locking
backend "s3" {
  bucket = "idx-capstone-tfstate-keilani"
  key    = "week-12/terraform.tfstate"
  region = "us-east-1"
  use_lockfile = true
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

# reference ecr repo instead of hard-coding account id
data "aws_ecr_repository" "property_api" {
  name = "property-api"
}

# create ecr lifecycle policy to delete old images
resource "aws_ecr_lifecycle_policy" "property_api" {
    repository = data.aws_ecr_repository.property_api.name
    
    policy = jsonencode({
        rules = [
        {
            rulePriority = 1
            description  = "Only keep 3 most recent images"
            selection    = {
            tagStatus     = "any"
            countType     = "imageCountMoreThan"
            countUnit     = "days"
            countNumber   = 3
            }
            action       = {
            type = "expire"
            }
        }
        ]
    })
    }



# ecs cluster & task definition
resource "aws_ecs_cluster" "training" {
  name = "training-cluster"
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

resource "aws_ecs_task_definition" "property_api" {
  family                   = "property-api"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = "256"
  memory                   = "512"

  execution_role_arn = aws_iam_role.ecs_execution.arn

  container_definitions = jsonencode([{
    name      = "property-api"
    image     = "911008223395.dkr.ecr.us-east-1.amazonaws.com/property-api:latest"
    essential = true

    portMappings = [{
      containerPort = 8080
      hostPort      = 8080
    }]
  }])
}

# add security group to allow traffic to the ECS task
resource "aws_security_group" "ecs_tasks" {
  name        = "property-api-sg"
  description = "Allow ECS task traffic"
  vpc_id      = module.vpc.vpc_id

  ingress {
    description = "Allow HTTP API traffic"
    from_port   = 8080
    to_port     = 8080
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


resource "aws_ecs_service" "property_api" {
  name            = "property-api-service"
  cluster         = aws_ecs_cluster.training.id
  task_definition = aws_ecs_task_definition.property_api.arn
  desired_count   = 1
  launch_type     = "FARGATE"

  network_configuration {
    subnets          = module.vpc.public_subnets
    security_groups  = [aws_security_group.ecs_tasks.id] # add security groups
    assign_public_ip = true
    }
}
