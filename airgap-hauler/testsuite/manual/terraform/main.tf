# Two hosts for trying aif-airgap by hand:
#   connected    in a public subnet, internet access; builds the bundle
#   airgapped    in a private subnet WITHOUT any route to the internet and with a security group that
#                only allows traffic inside the VPC; reachable through the connected host
terraform {
  required_version = ">= 1.6"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = var.region
  default_tags {
    tags = {
      Owner   = var.owner
      Project = "aif-airgap-hauler-manual"
    }
  }
}

locals {
  vpc_cidr = "10.99.0.0/16"
}

data "aws_ami" "al2023" {
  most_recent = true
  owners      = ["amazon"]

  filter {
    name   = "name"
    values = ["al2023-ami-2023.*-x86_64"]
  }
  filter {
    name   = "architecture"
    values = ["x86_64"]
  }
  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
}

resource "aws_key_pair" "manual" {
  key_name   = var.key_name
  public_key = var.public_key
}

resource "aws_vpc" "main" {
  cidr_block           = local.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags                 = { Name = "${var.name_prefix}-vpc" }
}

resource "aws_internet_gateway" "igw" {
  vpc_id = aws_vpc.main.id
  tags   = { Name = "${var.name_prefix}-igw" }
}

resource "aws_subnet" "public" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = "10.99.1.0/24"
  availability_zone       = var.availability_zone
  map_public_ip_on_launch = false
  tags                    = { Name = "${var.name_prefix}-public" }
}

# No route besides the implicit local route: there is no way out of this subnet.
resource "aws_subnet" "private" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = "10.99.2.0/24"
  availability_zone       = var.availability_zone
  map_public_ip_on_launch = false
  tags                    = { Name = "${var.name_prefix}-airgapped" }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id
  tags   = { Name = "${var.name_prefix}-public" }

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.igw.id
  }
}

resource "aws_route_table" "private" {
  vpc_id = aws_vpc.main.id
  tags   = { Name = "${var.name_prefix}-airgapped" }
}

resource "aws_route_table_association" "public" {
  subnet_id      = aws_subnet.public.id
  route_table_id = aws_route_table.public.id
}

resource "aws_route_table_association" "private" {
  subnet_id      = aws_subnet.private.id
  route_table_id = aws_route_table.private.id
}

resource "aws_security_group" "connected" {
  name        = "${var.name_prefix}-connected"
  description = "aif-airgap manual test: connected host"
  vpc_id      = aws_vpc.main.id
  tags        = { Name = "${var.name_prefix}-connected" }

  ingress {
    description = "SSH from the controller only"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = [var.controller_cidr]
  }
  ingress {
    description = "Everything inside the VPC"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = [local.vpc_cidr]
  }
  egress {
    description = "Internet access for building the bundle"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_security_group" "airgapped" {
  name        = "${var.name_prefix}-airgapped"
  description = "aif-airgap manual test: air-gapped host"
  vpc_id      = aws_vpc.main.id
  tags        = { Name = "${var.name_prefix}-airgapped" }

  ingress {
    description = "Everything inside the VPC (SSH from the connected host, registry tests)"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = [local.vpc_cidr]
  }
  # Defence in depth: besides having no route, the host may only talk inside the VPC.
  egress {
    description = "Inside the VPC only"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = [local.vpc_cidr]
  }
}

resource "aws_instance" "connected" {
  ami                         = data.aws_ami.al2023.id
  instance_type               = var.instance_type
  subnet_id                   = aws_subnet.public.id
  vpc_security_group_ids      = [aws_security_group.connected.id]
  key_name                    = aws_key_pair.manual.key_name
  associate_public_ip_address = true
  tags                        = { Name = "${var.name_prefix}-connected" }

  metadata_options {
    http_tokens = "required"
  }
  root_block_device {
    volume_size           = var.root_volume_gb
    volume_type           = "gp3"
    delete_on_termination = true
  }
}

resource "aws_instance" "airgapped" {
  ami                         = data.aws_ami.al2023.id
  instance_type               = var.instance_type
  subnet_id                   = aws_subnet.private.id
  vpc_security_group_ids      = [aws_security_group.airgapped.id]
  key_name                    = aws_key_pair.manual.key_name
  associate_public_ip_address = false
  tags                        = { Name = "${var.name_prefix}-airgapped" }

  metadata_options {
    http_tokens = "required"
  }
  root_block_device {
    volume_size           = var.root_volume_gb
    volume_type           = "gp3"
    delete_on_termination = true
  }
}

# ---------------------------------------------------------------------------------------------
# Rancher host. Installed while it can reach the internet, then isolated by switching the
# egress of its security group (rancher_isolated): from then on it can only pull images from
# a registry inside the VPC, i.e. the one served on the air-gapped host.
# ---------------------------------------------------------------------------------------------
resource "aws_security_group" "rancher" {
  count       = var.with_rancher ? 1 : 0
  name        = "${var.name_prefix}-rancher"
  description = "aif-airgap manual test: Rancher host"
  vpc_id      = aws_vpc.main.id
  tags        = { Name = "${var.name_prefix}-rancher" }

  ingress {
    description = "SSH from the controller"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = [var.controller_cidr]
  }
  ingress {
    description = "Rancher UI from the controller"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = [var.controller_cidr]
  }
  ingress {
    description = "Everything inside the VPC (Kubernetes API, registry clients, SSH from the other hosts)"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = [local.vpc_cidr]
  }
  egress {
    description = var.rancher_isolated ? "Inside the VPC only (isolated)" : "Internet access for the installation"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = var.rancher_isolated ? [local.vpc_cidr] : ["0.0.0.0/0"]
  }
}

resource "aws_instance" "rancher" {
  count                       = var.with_rancher ? 1 : 0
  ami                         = data.aws_ami.al2023.id
  instance_type               = var.rancher_instance_type
  subnet_id                   = aws_subnet.public.id
  vpc_security_group_ids      = [aws_security_group.rancher[0].id]
  key_name                    = aws_key_pair.manual.key_name
  associate_public_ip_address = true
  tags                        = { Name = "${var.name_prefix}-rancher" }

  metadata_options {
    http_tokens = "required"
  }
  root_block_device {
    volume_size           = var.rancher_volume_gb
    volume_type           = "gp3"
    delete_on_termination = true
  }
}
