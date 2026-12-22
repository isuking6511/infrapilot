module "vpc" {
  source       = "./modules/vpc"
  vpc_cidr     = var.vpc_cidr
  subnet1_cidr = var.subnet1_cidr
  subnet2_cidr = var.subnet2_cidr
  subnet3_cidr = var.subnet3_cidr
  subnet4_cidr = var.subnet4_cidr
  az_a         = var.az_a
  az_b         = var.az_b
}

module "security" {
  source = "./modules/security"
  my_ip  = var.my_ip
  vpc_id = module.vpc.vpc_id
}

# 투표/댓글은 재생성 불가한 사용자 데이터라 캐시(Redis) 대신 DynamoDB에 영속.
# 접근은 노드 IAM Role로만 (compute 모듈의 social-table 정책).
module "dynamodb" {
  source = "./modules/dynamodb"
}

# 웹/스캐너 공용 이미지 레지스트리 (infrapilot-web 하나).
module "ecr" {
  source = "./modules/ecr"
}

module "compute" {
  source           = "./modules/compute"
  subnet_id        = module.vpc.public_subnet1_id
  sg_id            = module.security.sg_id
  key_name         = var.key_name
  social_table_arn = module.dynamodb.table_arn
}

# 모니터링 
module "monitoring" {
  source    = "./modules/monitoring"
  vpc_id    = module.vpc.vpc_id
  subnet_id = module.vpc.public_subnet1_id
  k3s_sg_id = module.security.sg_id
  key_name  = var.key_name
}

module "cicd" {
  source             = "./modules/cicd"
  ecr_repository_arn = module.ecr.repository_arn
  github_repo        = "isuking6511/infrapilot"
}

module "dns" {
  source                 = "./modules/dns"
  domain_name            = "pickboard.site"
  cloudfront_domain_name = module.edge.cloudfront_domain_name
  cloudfront_zone_id     = module.edge.cloudfront_zone_id
}

module "edge" {
  source        = "./modules/edge"
  domain_name   = "pickboard.site"
  zone_id       = module.dns.zone_id
  origin_domain = module.compute.k3s_public_dns
}