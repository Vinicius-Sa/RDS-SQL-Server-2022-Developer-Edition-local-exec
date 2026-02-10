#------------------------------------------------------------------------------
# RDS SQL Server 2022 Developer Edition
# Based on: https://aws.amazon.com/blogs/database/create-a-sql-server-developer-edition-instance-on-amazon-rds-for-sql-server/
#
#
# NOTE: Developer Edition is only available in:
#   - US East (N. Virginia) - us-east-1 ✓
#   - US West (Oregon) - us-west-2
#   - Asia Pacific (Tokyo) - ap-northeast-1
#
# IMPORTANT: Terraform's aws_rds_custom_db_engine_version does NOT support yet
# sqlserver-dev-ee engine. Must use AWS CLI via null_resource.
#------------------------------------------------------------------------------

locals {
  app_name = var._app_name
  db_name  = "db-name-${var._env}"

  # New instance configuration
  new_instance_identifier = "${local.db_name}-sql2022-developer"

  # CEV naming: major-version.minor-version.customized-string
  # Base version must be 16.00.4215.2 or higher (SQL Server 2022 CU21+)
  cev_base_version = "16.00.4215.2"
  cev_name         = "${local.cev_base_version}.${local.db_name}-cev"

  instance_class = "db.m6i.large" # Only M6i and R6i supported for Developer Edition

  # S3 bucket and files (files in root of bucket, no prefix)
  s3_bucket = ""
  iso_file  = "SQLServer2022-x64-ENU-Dev.iso"
  cu_file   = "sqlserver2022-kb5065865-x64_d3f857bf4df7a52fc5597a040c5846aedff394e0.exe"
}

#------------------------------------------------------------------------------
# Custom Engine Version (CEV) for SQL Server 2022 Developer Edition
# 
# Per AWS documentation, use: aws rds create-custom-db-engine-version
# Terraform's aws_rds_custom_db_engine_version does NOT support sqlserver-dev-ee
#------------------------------------------------------------------------------
resource "null_resource" "create_cev" {
  triggers = {
    cev_name  = local.cev_name
    s3_bucket = local.s3_bucket
    iso_file  = local.iso_file
    cu_file   = local.cu_file
  }

  provisioner "local-exec" {
    command = <<-EOT
      # Check if CEV already exists
      CEV_STATUS=$(aws rds describe-db-engine-versions \
        --engine sqlserver-dev-ee \
        --engine-version "${local.cev_name}" \
        --region us-east-1 \
        --query 'DBEngineVersions[0].Status' \
        --output text 2>/dev/null || echo "NOT_FOUND")

      if [ "$CEV_STATUS" = "available" ]; then
        echo "CEV ${local.cev_name} already exists and is available"
        exit 0
      elif [ "$CEV_STATUS" = "NOT_FOUND" ] || [ "$CEV_STATUS" = "None" ] || [ -z "$CEV_STATUS" ]; then
        echo "Creating CEV ${local.cev_name}..."
        aws rds create-custom-db-engine-version \
          --engine sqlserver-dev-ee \
          --engine-version "${local.cev_name}" \
          --region us-east-1 \
          --database-installation-files-s3-bucket-name "${local.s3_bucket}" \
          --database-installation-files "${local.iso_file}" "${local.cu_file}"
        
        if [ $? -ne 0 ]; then
          echo "Failed to create CEV"
          exit 1
        fi
      else
        echo "CEV ${local.cev_name} exists with status: $CEV_STATUS"
      fi
    EOT
  }
}

resource "null_resource" "wait_for_cev" {
  depends_on = [null_resource.create_cev]

  triggers = {
    cev_name = local.cev_name
  }

  provisioner "local-exec" {
    command = <<-EOT
      echo "Waiting for CEV ${local.cev_name} to become available (this takes 15-30 minutes)..."
      MAX_ATTEMPTS=60
      ATTEMPT=0
      
      while [ $ATTEMPT -lt $MAX_ATTEMPTS ]; do
        CEV_STATUS=$(aws rds describe-db-engine-versions \
          --engine sqlserver-dev-ee \
          --engine-version "${local.cev_name}" \
          --region us-east-1 \
          --include-all \
          --query 'DBEngineVersions[0].Status' \
          --output text 2>/dev/null || echo "NOT_FOUND")
        
        echo "Attempt $((ATTEMPT+1))/$MAX_ATTEMPTS: CEV status is $CEV_STATUS"
        
        if [ "$CEV_STATUS" = "available" ]; then
          echo "CEV is now available!"
          exit 0
        elif [ "$CEV_STATUS" = "failed" ] || [ "$CEV_STATUS" = "incompatible-installation-media" ]; then
          echo "CEV creation failed with status: $CEV_STATUS"
          # Get failure reason
          aws rds describe-db-engine-versions \
            --engine sqlserver-dev-ee \
            --engine-version "${local.cev_name}" \
            --region us-east-1 \
            --include-all
          exit 1
        fi
        
        ATTEMPT=$((ATTEMPT+1))
        sleep 30
      done
      
      echo "Timeout waiting for CEV to become available"
      exit 1
    EOT
  }
}

#------------------------------------------------------------------------------
# Parameter Group for SQL Server 2022 Developer Edition
# Developer Edition uses the same parameter family as Enterprise (sqlserver-ee-16.0)
#------------------------------------------------------------------------------
resource "aws_db_parameter_group" "sql2022_dev" {
  name        = "${local.db_name}-sql2022-dev-params"
  family      = "sqlserver-ee-16.0"
  description = "Parameter group for ${local.db_name} SQL Server 2022 Developer"

  tags = {
    Name   = "${local.db_name}-sql2022-dev-params"
    app    = local.app_name
  }
}

#------------------------------------------------------------------------------
# Option Group for SQL Server 2022 Developer Edition (with backup/restore)
# Use engine_name = "sqlserver-ee" for option groups
#------------------------------------------------------------------------------
resource "aws_db_option_group" "sql2022_dev" {
  name                     = "${local.db_name}-sql2022-dev-options"
  engine_name              = "sqlserver-ee" # Use EE for option groups, NOT sqlserver-dev-ee
  major_engine_version     = "16.00"
  option_group_description = "Option group for ${local.db_name} SQL Server 2022 Developer"

  option {
    option_name = "SQLSERVER_BACKUP_RESTORE"

    option_settings {
      name  = "IAM_ROLE_ARN"
      value = "arn:aws:iam::234459823817:role/au-rds-backup-restore"
    }
  }

  tags = {
    Name   = "${local.db_name}-sql2022-dev-options"
    app    = local.app_name
  }

  lifecycle {
    create_before_destroy = true
  }
}

#------------------------------------------------------------------------------
# NEW RDS Instance - SQL Server 2022 Developer Edition
# Per AWS documentation:
#   --engine sqlserver-dev-ee
#   --license-model bring-your-own-license
#------------------------------------------------------------------------------
resource "aws_db_instance" "sql2022_dev" {
  identifier = local.new_instance_identifier

  # Engine configuration - per AWS documentation
  engine         = "sqlserver-dev-ee"
  engine_version = local.cev_name
  license_model  = "bring-your-own-license"
  instance_class = local.instance_class

  # Storage
  allocated_storage     = 60
  max_allocated_storage = 100
  storage_type          = "gp3"
  storage_encrypted     = true
  kms_key_id            = data.aws_kms_key.default.arn

  # Network
  db_subnet_group_name   = "dev-db-sec"
  vpc_security_group_ids = [aws_security_group.db_sg.id]
  availability_zone      = "us-east-1b"
  publicly_accessible    = false
  port                   = 1433

  # Authentication
  username                    = ""
  manage_master_user_password = true

  # Parameter and Option groups
  parameter_group_name = aws_db_parameter_group.sql2022_dev.name
  option_group_name    = aws_db_option_group.sql2022_dev.name

  # Backup configuration
  backup_retention_period   = 0
  maintenance_window        = "sat:06:00-sat:06:30"
  copy_tags_to_snapshot     = true
  delete_automated_backups  = false
  deletion_protection       = true
  skip_final_snapshot       = false
  final_snapshot_identifier = "${local.new_instance_identifier}-final-snapshot"

  # Other settings - per AWS documentation, no multi-az for Developer Edition
  auto_minor_version_upgrade = false
  multi_az                   = false
  timezone                   = "UTC"

  tags = {
    Name         = local.new_instance_identifier
    app          = local.app_name
    run-schedule = "US/Eastern:suspend-only"
  }

  lifecycle {
    prevent_destroy = true
  }

  depends_on = [
    null_resource.wait_for_cev,
    aws_db_option_group.sql2022_dev,
    aws_db_parameter_group.sql2022_dev
  ]
}

#------------------------------------------------------------------------------
# Outputs
#------------------------------------------------------------------------------
output "cev_name" {
  description = "Custom Engine Version name"
  value       = local.cev_name
}

output "db_instance_identifier" {
  description = "RDS instance identifier"
  value       = aws_db_instance.sql2022_dev.identifier
}

output "db_instance_endpoint" {
  description = "RDS instance endpoint"
  value       = aws_db_instance.sql2022_dev.endpoint
}

output "db_master_user_secret_arn" {
  description = "ARN of the Secrets Manager secret containing master password"
  value       = aws_db_instance.sql2022_dev.master_user_secret[0].secret_arn
}
