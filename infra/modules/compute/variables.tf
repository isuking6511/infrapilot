variable "key_name" {
  type    = string
  default = "infrapilot"

}

variable "subnet_id" {
  type = string
}

variable "sg_id" {
  type = string
}

variable "social_table_arn" {
  type        = string
  description = "투표·댓글 DynamoDB 테이블 ARN (노드 Role 권한 범위)"
}
