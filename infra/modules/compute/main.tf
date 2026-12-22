# Ubuntu 24.04 LTS arm64 (K3s용)
data "aws_ami" "ubuntu_arm64" {
  most_recent = true
  owners      = ["099720109477"] # Canonical 공식 ID

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-arm64-server-*"]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
}

# K3s EC2 IAM Role — 노드가 ECR에서 이미지를 pull(ReadOnly). SSM 관리 권한은 cicd 모듈이 추가.
# (rds:DescribeDBInstances 정책은 Lambda 시절 흔적이라 제거 — 엔드포인트는 K8s Secret으로 주입)
resource "aws_iam_role" "k3s_ec2" {
  name = "infrapilot-k3s-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "ecr_readonly" {
  role       = aws_iam_role.k3s_ec2.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly"
}

# 투표·댓글 테이블 하나에 쓰기·조회만 허용 (삭제·스캔·다른 테이블 접근 불가).
# 한계: 노드 Role이라 같은 노드의 다른 파드도 이 권한을 쓸 수 있음 → 권한 범위를 좁혀 피해를 제한.
resource "aws_iam_role_policy" "social_table" {
  name = "social-table"
  role = aws_iam_role.k3s_ec2.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["dynamodb:PutItem", "dynamodb:Query"]
      Resource = var.social_table_arn
    }]
  })
}

resource "aws_iam_instance_profile" "k3s_ec2" {
  name = "infrapilot-k3s-profile"
  role = aws_iam_role.k3s_ec2.name
}

# 메인 EC2 (K3s) - arm64
resource "aws_instance" "pilot_ec2" {
  ami                         = data.aws_ami.ubuntu_arm64.id
  instance_type               = "t4g.small"
  subnet_id                   = var.subnet_id
  vpc_security_group_ids      = [var.sg_id]
  key_name                    = var.key_name
  associate_public_ip_address = true
  iam_instance_profile        = aws_iam_instance_profile.k3s_ec2.name

  # 주의: user_data를 고치면 AWS가 인스턴스를 stop→start 해서 퍼블릭 IP가 바뀐다.
  # 그래서 살아있는 노드의 user_data는 건드리지 않고, 추가 설정은 Ansible로 한다.
  # (Ubuntu 24.04엔 apt `awscli` 패키지가 없어 아래 설치는 실패함 → Ansible ecr-auth 롤이 snap으로 설치)
  user_data = <<-EOF
#!/bin/bash
fallocate -l 1G /swapfile
chmod 600 /swapfile
mkswap /swapfile
swapon /swapfile
echo '/swapfile none swap sw 0 0' >> /etc/fstab
sysctl vm.swappiness=10

# AWS CLI 설치 (ECR 로그인용)
apt-get update -y
apt-get install -y awscli
EOF

  # IMDSv2 강제. hop 2 = 파드가 노드 Role의 임시 자격증명을 받으려면 필요(파드 네트워크가 1홉 추가).
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 2
  }

  root_block_device {
    volume_size = 20
    volume_type = "gp3"
  }

  tags = {
    Name = "infrapilot"
  }

  # most_recent=true인 data.aws_ami는 Canonical이 새 빌드를 낼 때마다 id가 바뀐다.
  # ami는 변경 불가 속성이라 그대로 두면 plan/apply 때마다 이 살아있는 K3s 노드가
  # destroy→recreate(replace) 대상이 됨 — ignore_changes로 drift를 무시해 방지.
  # AMI를 실제로 올리고 싶을 때는 이 줄을 잠깐 지우고 의도적으로 apply할 것.
  lifecycle {
    ignore_changes = [ami]
  }
}
# SSM Session Manager: SSH 포트·IP 화이트리스트 없이 IAM 인증으로 노드 접속
resource "aws_iam_role_policy_attachment" "k3s_ssm" {
  role       = aws_iam_role.k3s_ec2.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_eip" "k3s" {
  domain = "vpc"
  tags   = { Name = "infrapilot-k3s" }
}

resource "aws_eip_association" "k3s" {
  instance_id   = aws_instance.pilot_ec2.id # 모듈 안 K3s 인스턴스 리소스 이름에 맞춰
  allocation_id = aws_eip.k3s.id
}