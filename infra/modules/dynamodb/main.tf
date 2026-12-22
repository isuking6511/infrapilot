# 투표·댓글 저장소. 접근 패턴이 "종목+TF로 조회"뿐이라 JOIN이 필요 없음 → 상시 과금되는 RDS 대신 DynamoDB.
#
# 키 설계 (단일 테이블)
#   투표: PK = "BTC/KRW#1h", SK = "VOTE#<voter_hash>"        같은 키에 다시 쓰면 덮어씀 → 1인 1표
#   댓글: PK = "BTC/KRW#1h", SK = "COMMENT#<UTC시각>#<id>"   SK 역순 조회 → 최신순
resource "aws_dynamodb_table" "social" {
  name = "infrapilot-social"

  # 온디맨드는 상시 무료 한도(25 RCU/WCU)가 적용되지 않아 프로비저닝 모드로 고정.
  # 오토스케일링은 두지 않음: 한도를 넘으면 과금 대신 스로틀링 → 투표·댓글만 503.
  billing_mode   = "PROVISIONED"
  read_capacity  = 5
  write_capacity = 5

  hash_key  = "PK"
  range_key = "SK"

  # 키로 쓰는 속성만 선언 (direction, content 등은 스키마 없이 저장)
  attribute {
    name = "PK"
    type = "S"
  }

  attribute {
    name = "SK"
    type = "S"
  }

  # 재생성 불가한 사용자 데이터 → 실수로 destroy 해도 AWS가 거부.
  # 철수할 때는 false로 바꿔 apply한 뒤 destroy.
  deletion_protection_enabled = true

  # PITR(시점 복구)은 유료라 끔($0 원칙). 백업이 필요하면 JSON으로 덤프.
  point_in_time_recovery {
    enabled = false
  }

  tags = {
    Name = "infrapilot-social"
  }
}
