"""투표·댓글 저장소 (DynamoDB 단일 테이블).

왜 DynamoDB: 접근 패턴이 "종목+TF로 조회"뿐이라 JOIN이 필요 없고, 무료 한도 안에서 운영된다.

키 설계 (infra/modules/dynamodb/main.tf와 짝)
- 투표: PK="BTC/KRW#1h", SK="VOTE#<voter_hash>"       같은 키는 덮어씀 → 1인 1표
- 댓글: PK="BTC/KRW#1h", SK="COMMENT#<UTC시각>#<id>"  SK 역순 조회 → 최신순

인증: 비밀번호 없음. boto3가 노드 IAM Role의 임시 자격증명을 자동으로 받아 쓴다 (CLAUDE.md §5.3).
로컬: AWS_ENDPOINT_URL_DYNAMODB 환경변수로 dynamodb-local을 바라본다 (docker-compose.yaml).
"""

import os
import threading
import uuid
from datetime import datetime, timezone

import boto3
from botocore.config import Config

# DB가 느려도 요청이 오래 매달리지 않게 짧게 끊는다(boto3 기본값은 60초). 실패하면 API가 503을 돌려준다.
_CONFIG = Config(
    connect_timeout=1,
    read_timeout=2,
    retries={"mode": "standard", "total_max_attempts": 2},
)

_client = None
_client_lock = threading.Lock()


def _db():
    """클라이언트는 프로세스당 하나. 생성 비용(메모리 약 12MB)이 크고 생성 과정은 thread-safe가 아니라
    락으로 한 번만 만든다. 만들어진 클라이언트는 여러 스레드가 같이 써도 안전하다."""
    global _client
    if _client is None:
        with _client_lock:
            if _client is None:
                _client = boto3.client(
                    "dynamodb",
                    region_name=os.environ.get("AWS_REGION", "ap-northeast-2"),
                    config=_CONFIG,
                )
    return _client


def warm_up() -> None:
    """웹 기동 시 클라이언트를 미리 만든다. 조회는 하지 않으므로 DynamoDB 장애가 기동을 막지 않는다."""
    _db()


def _table() -> str:
    return os.environ.get("DYNAMODB_TABLE", "infrapilot-social")


def _pk(symbol: str, timeframe: str) -> str:
    return f"{symbol}#{timeframe}"


def _iso_utc(dt: datetime) -> str:
    """'Z'가 붙은 UTC 문자열. 마이크로초까지 자릿수를 고정해야 문자열 정렬 = 시간 정렬이 된다(SK에 사용)."""
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")


def vote_item(symbol: str, timeframe: str, direction: int, voter_hash: str, created_at: str) -> dict:
    return {
        "PK": {"S": _pk(symbol, timeframe)},
        "SK": {"S": f"VOTE#{voter_hash}"},
        "direction": {"N": str(direction)},
        "created_at": {"S": created_at},
    }


def comment_item(symbol: str, timeframe: str, content: str, author_hash: str, created_at: str, uid: str) -> dict:
    return {
        "PK": {"S": _pk(symbol, timeframe)},
        "SK": {"S": f"COMMENT#{created_at}#{uid}"},   # uid: 같은 시각의 댓글끼리 덮어쓰지 않게
        "content": {"S": content},
        "author_hash": {"S": author_hash},
        "created_at": {"S": created_at},
    }


def cast_vote(symbol: str, timeframe: str, direction: int, voter_hash: str) -> None:
    """찬(1)/반(-1) 투표. 같은 voter_hash가 다시 투표하면 기존 표를 덮어쓴다(누적 아님) —
    "1인 1표" 원칙(voter_hash 단위, IP 우회는 못 막는 한계는 CLAUDE.md §5.4에 명시)."""
    now = _iso_utc(datetime.now(timezone.utc))
    _db().put_item(TableName=_table(), Item=vote_item(symbol, timeframe, direction, voter_hash, now))


def get_vote_summary(symbol: str, timeframe: str) -> dict:
    """종목·TF의 찬/반 집계. 별도 카운터 없이 표를 직접 세므로 집계가 어긋날 일이 없다
    (트레이드오프: 표가 많아지면 읽기 비용 증가 → 그때 카운터 도입)."""
    bull = bear = 0
    # 응답이 1MB를 넘으면 나눠서 오므로 paginator로 끝까지 읽는다.
    pages = _db().get_paginator("query").paginate(
        TableName=_table(),
        KeyConditionExpression="PK = :pk AND begins_with(SK, :prefix)",
        ExpressionAttributeValues={":pk": {"S": _pk(symbol, timeframe)}, ":prefix": {"S": "VOTE#"}},
        ProjectionExpression="direction",
        ConsistentRead=True,   # 방금 누른 내 표가 바로 집계에 보이게
    )
    for page in pages:
        for item in page["Items"]:
            if item["direction"]["N"] == "1":
                bull += 1
            else:
                bear += 1
    return {"bull": bull, "bear": bear}


def add_comment(symbol: str, timeframe: str, content: str, author_hash: str) -> None:
    """댓글 저장. 길이 검증은 API 레이어(pydantic, 400자)가 한다."""
    now = _iso_utc(datetime.now(timezone.utc))
    item = comment_item(symbol, timeframe, content, author_hash, now, uuid.uuid4().hex[:12])
    _db().put_item(TableName=_table(), Item=item)


def get_comments(symbol: str, timeframe: str, limit: int = 50) -> list[dict]:
    """최신순 댓글. XSS 방지(HTML 이스케이프)는 렌더링 시점(프론트)에서 처리.
    limit(API 상한 200) × 댓글 최대 크기(약 2KB) < 1MB라 한 번의 Query로 충분하다."""
    res = _db().query(
        TableName=_table(),
        KeyConditionExpression="PK = :pk AND begins_with(SK, :prefix)",
        ExpressionAttributeValues={":pk": {"S": _pk(symbol, timeframe)}, ":prefix": {"S": "COMMENT#"}},
        ScanIndexForward=False,
        Limit=limit,
        ConsistentRead=True,   # 방금 쓴 내 댓글이 바로 보이게
    )
    return [
        {"content": i["content"]["S"], "author_hash": i["author_hash"]["S"], "created_at": i["created_at"]["S"]}
        for i in res["Items"]
    ]
