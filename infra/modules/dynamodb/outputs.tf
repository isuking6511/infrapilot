output "table_name" {
  value       = aws_dynamodb_table.social.name
  description = "투표·댓글 테이블 이름 (웹 파드 환경변수로 주입)"
}

output "table_arn" {
  value       = aws_dynamodb_table.social.arn
  description = "투표·댓글 테이블 ARN (노드 Role 권한을 이 테이블로만 제한할 때 사용)"
}
