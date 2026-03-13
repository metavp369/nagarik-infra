# -----------------------------------------------------------------------------
# ECS + ALB for Nagarik Backend (Fargate)
# -----------------------------------------------------------------------------

locals {
  project     = "Nagarik"
  environment = "dev"

  # Change if your API listens on different port
  container_port = 8001

  # Your ECR image (recommended to pass via variable)
  image_uri = var.backend_image_uri
}

# CloudWatch Logs for ECS
resource "aws_cloudwatch_log_group" "backend" {
  name              = "/ecs/${local.project}-${local.environment}-backend"
  retention_in_days = 14
}

# --------------------
# Security Groups
# --------------------

# ALB SG: allow inbound HTTP from internet
resource "aws_security_group" "alb_sg" {
  name        = "${local.project}-${local.environment}-alb-sg"
  description = "ALB security group"
  vpc_id      = module.vpc.vpc_id

  ingress {
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# ECS SG: allow inbound only from ALB on app port
resource "aws_security_group" "ecs_sg" {
  name        = "${local.project}-${local.environment}-ecs-sg"
  description = "ECS tasks security group"
  vpc_id      = module.vpc.vpc_id

  ingress {
    from_port       = local.container_port
    to_port         = local.container_port
    protocol        = "tcp"
    security_groups = [aws_security_group.alb_sg.id]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# Allow ECS -> Aurora on 5432 by adding rule into Aurora SG
resource "aws_security_group_rule" "aurora_allow_ecs" {
  type                     = "ingress"
  from_port                = 5432
  to_port                  = 5432
  protocol                 = "tcp"
  security_group_id        = module.aurora.security_group_id
  source_security_group_id = aws_security_group.ecs_sg.id
}

# --------------------
# ALB
# --------------------
resource "aws_lb" "backend_alb" {
  name               = "${local.project}-${local.environment}-alb"
  load_balancer_type = "application"
  security_groups    = [aws_security_group.alb_sg.id]
  subnets            = module.vpc.public_subnet_ids
}

resource "aws_lb_target_group" "backend_tg" {
  name        = "${local.project}-${local.environment}-tg"
  port        = local.container_port
  protocol    = "HTTP"
  vpc_id      = module.vpc.vpc_id
  target_type = "ip"

  health_check {
    path                = "/health"
    protocol            = "HTTP"
    matcher             = "200-399"
    interval            = 30
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }
}

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.backend_alb.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.backend_tg.arn
  }
}

# --------------------
# ECS Cluster
# --------------------
resource "aws_ecs_cluster" "backend" {
  name = "${local.project}-${local.environment}-cluster"
}

# --------------------
# IAM Roles (Execution + Task)
# --------------------
data "aws_iam_policy_document" "ecs_task_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "ecs_execution_role" {
  name               = "${local.project}-${local.environment}-ecs-exec-role"
  assume_role_policy = data.aws_iam_policy_document.ecs_task_assume.json
}

resource "aws_iam_role_policy_attachment" "ecs_exec_policy" {
  role       = aws_iam_role.ecs_execution_role.name
  policy_arn  = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

resource "aws_iam_role" "ecs_task_role" {
  name               = "${local.project}-${local.environment}-ecs-task-role"
  assume_role_policy = data.aws_iam_policy_document.ecs_task_assume.json
}

# --------------------
# Task Definition
# --------------------
resource "aws_ecs_task_definition" "backend" {
  family                   = "${local.project}-${local.environment}-backend"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = "256"
  memory                   = "512"
  execution_role_arn       = aws_iam_role.ecs_execution_role.arn
  task_role_arn            = aws_iam_role.ecs_task_role.arn

  container_definitions = jsonencode([
    {
      name      = "backend"
      image     = local.image_uri
      essential = true

      portMappings = [
        {
          containerPort = local.container_port
          hostPort      = local.container_port
          protocol      = "tcp"
        }
      ]

      environment = [
        { name = "RUN_MODE", value = "api" },
        { name = "DB_HOST", value = module.aurora.cluster_endpoint },
        { name = "DB_PORT", value = tostring(module.aurora.cluster_port) },
        { name = "DB_NAME", value = module.aurora.database_name },
        { name = "DB_USER", value = "Nagarik_admin" }
      ]

      # If your app needs DB password, better pull from Secrets Manager
      secrets = [
        { name = "DB_PASSWORD", valueFrom = module.aurora.secret_arn }
      ]

      logConfiguration = {
        logDriver = "awslogs"
        options = {
          awslogs-group         = aws_cloudwatch_log_group.backend.name
          awslogs-region        = "ap-south-1"
          awslogs-stream-prefix = "ecs"
        }
      }
    }
  ])
}

# --------------------
# ECS Service
# --------------------
resource "aws_ecs_service" "backend" {
  name            = "${local.project}-${local.environment}-service"
  cluster         = aws_ecs_cluster.backend.id
  task_definition = aws_ecs_task_definition.backend.arn
  desired_count   = var.backend_desired_count
  launch_type     = "FARGATE"

  network_configuration {
    subnets         = module.vpc.private_subnet_ids
    security_groups = [aws_security_group.ecs_sg.id]
    assign_public_ip = false
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.backend_tg.arn
    container_name   = "backend"
    container_port   = local.container_port
  }

  depends_on = [aws_lb_listener.http]
}

# --------------------
# Outputs
# --------------------
output "backend_alb_dns" {
  value = aws_lb.backend_alb.dns_name
}
