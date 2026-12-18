variable "repository" { type = string }     # ORG/REPO
variable "connection_arn" { type = string } # conexion ya autorizada
variable "stacks" { type = set(string) }    # ["stacks/app"]: un pipeline por stack

resource "aws_security_group" "runner" {
  name        = "terraform-pipeline"
  description = "Terraform pipeline, egress only"
  vpc_id      = var.vpc_id

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_s3_bucket" "artifacts" {
  bucket        = "pipeline-${var.account_id}-${var.region}"
  force_destroy = true
}

locals {
  builds = {
    pipeline-plan   = "plan -input=false -lock-timeout=5m -out=tfplan -var-file=\"$PWD/accounts/${var.environment}.tfvars\""
    terraform-apply = "apply -input=false -lock-timeout=5m tfplan" # solo el plan ya aprobado
  }
}

# El plan corre antes de la aprobacion: rol propio, de solo lectura e inaccesible desde GitHub.
resource "aws_iam_role" "plan" {
  name = "pipeline-plan"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "codebuild.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = { ArnLike = { "aws:SourceArn" = "arn:aws:codebuild:*:${var.account_id}:project/pipeline-plan" } }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "plan" {
  role       = aws_iam_role.plan.name
  policy_arn = "arn:aws:iam::aws:policy/ReadOnlyAccess"
}

resource "aws_iam_role_policy" "plan" {
  role = aws_iam_role.plan.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["s3:PutObject", "s3:DeleteObject"]
        Resource = "arn:aws:s3:::tfstate-${var.account_id}-${var.region}/*.tflock"
      },
      {
        Effect   = "Allow"
        Action   = "s3:PutObject"
        Resource = "${aws_s3_bucket.artifacts.arn}/*"
      },
      {
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.terraform["pipeline-plan"].arn}:*"
      },
      {
        Effect   = "Allow"
        Action   = ["ec2:CreateNetworkInterface", "ec2:DeleteNetworkInterface"]
        Resource = "*"
      },
      {
        Effect    = "Allow"
        Action    = "ec2:CreateNetworkInterfacePermission"
        Resource  = "arn:aws:ec2:${var.region}:${var.account_id}:network-interface/*"
        Condition = { StringEquals = { "ec2:AuthorizedService" = "codebuild.amazonaws.com" } }
      },
    ]
  })
}

resource "aws_cloudwatch_log_group" "terraform" {
  for_each          = local.builds
  name              = "/aws/codebuild/${each.key}"
  retention_in_days = 30
}

# Dos proyectos, pipeline-plan y terraform-apply, cada uno con el rol del mismo nombre.
resource "aws_codebuild_project" "terraform" {
  for_each     = local.builds
  name         = each.key
  service_role = "arn:aws:iam::${var.account_id}:role/${each.key}"
  depends_on   = [aws_iam_role_policy.plan, aws_iam_role_policy_attachment.plan]

  source {
    type = "CODEPIPELINE"
    buildspec = yamlencode({
      version = 0.2
      phases = { build = { commands = [
        "terraform -chdir=\"$STACK\" init -backend-config=\"$PWD/accounts/${var.environment}.s3.tfbackend\"",
        "terraform -chdir=\"$STACK\" ${each.value}",
      ] } }
      artifacts = { files = ["**/*"], exclude-paths = ["**/.terraform/**/*"] }
    })
  }

  artifacts { type = "CODEPIPELINE" }

  environment {
    type         = "LINUX_CONTAINER"
    compute_type = "BUILD_GENERAL1_SMALL"
    image        = "public.ecr.aws/hashicorp/terraform:1.17.3"
  }

  vpc_config {
    vpc_id             = var.vpc_id
    subnets            = var.private_subnet_ids
    security_group_ids = [aws_security_group.runner.id]
  }
}

resource "aws_iam_role" "pipeline" {
  name = "codepipeline-terraform"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "codepipeline.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = { StringEquals = { "aws:SourceAccount" = var.account_id } }
    }]
  })
}

resource "aws_iam_role_policy" "pipeline" {
  role = aws_iam_role.pipeline.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["codeconnections:UseConnection", "codestar-connections:UseConnection"]
        Resource = var.connection_arn
      },
      {
        Effect   = "Allow"
        Action   = ["codebuild:StartBuild", "codebuild:BatchGetBuilds"]
        Resource = [for p in aws_codebuild_project.terraform : p.arn]
      },
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject*", "s3:PutObject*", "s3:GetBucket*"]
        Resource = [aws_s3_bucket.artifacts.arn, "${aws_s3_bucket.artifacts.arn}/*"]
      },
    ]
  })
}

resource "aws_codepipeline" "terraform" {
  for_each      = var.stacks
  name          = replace(each.value, "/", "-")
  role_arn      = aws_iam_role.pipeline.arn
  pipeline_type = "V2"
  depends_on    = [aws_iam_role_policy.pipeline, aws_codebuild_project.terraform]

  artifact_store {
    type     = "S3"
    location = aws_s3_bucket.artifacts.bucket
  }

  # Solo arranca si cambia este stack o los valores de las cuentas.
  trigger {
    provider_type = "CodeStarSourceConnection"
    git_configuration {
      source_action_name = "GitHub"
      push {
        branches { includes = ["main"] }
        file_paths { includes = ["${each.value}/**", "accounts/**"] }
      }
    }
  }

  stage {
    name = "Source"
    action {
      name             = "GitHub"
      category         = "Source"
      owner            = "AWS"
      provider         = "CodeStarSourceConnection"
      version          = "1"
      output_artifacts = ["source"]
      configuration    = { ConnectionArn = var.connection_arn, FullRepositoryId = var.repository, BranchName = "main" }
    }
  }

  stage {
    name = "Plan"
    action {
      name             = "Plan"
      category         = "Build"
      owner            = "AWS"
      provider         = "CodeBuild"
      version          = "1"
      input_artifacts  = ["source"]
      output_artifacts = ["plan"]
      configuration = {
        ProjectName          = "pipeline-plan"
        EnvironmentVariables = jsonencode([{ name = "STACK", value = each.value }])
      }
    }
  }

  # Nada se aplica hasta que alguien aprueba aqui.
  stage {
    name = "Approve"
    action {
      name     = "Approve"
      category = "Approval"
      owner    = "AWS"
      provider = "Manual"
      version  = "1"
    }
  }

  stage {
    name = "Apply"
    action {
      name            = "Apply"
      category        = "Build"
      owner           = "AWS"
      provider        = "CodeBuild"
      version         = "1"
      input_artifacts = ["plan"] # aplica exactamente el plan aprobado
      configuration = {
        ProjectName          = "terraform-apply"
        EnvironmentVariables = jsonencode([{ name = "STACK", value = each.value }])
      }
    }
  }
}
