"""투표·댓글 저장소 테스트 — moto(메모리 DynamoDB)로 실제 boto3 호출을 검증. AWS 접속 없음."""

import importlib.util
from datetime import datetime, timedelta, timezone
from pathlib import Path

import boto3
import pytest
from moto import mock_aws

from infrapilot.db import repository as repo


@pytest.fixture
def table(monkeypatch):
    for k in ("AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN"):
        monkeypatch.setenv(k, "testing")   # 실수로도 실제 계정을 쓰지 않게
    monkeypatch.delenv("AWS_ENDPOINT_URL_DYNAMODB", raising=False)
    monkeypatch.setenv("AWS_REGION", "ap-northeast-2")
    monkeypatch.setenv("DYNAMODB_TABLE", "test-social")
    monkeypatch.setattr(repo, "_client", None)
    with mock_aws():
        boto3.client("dynamodb", region_name="ap-northeast-2").create_table(
            TableName="test-social", BillingMode="PAY_PER_REQUEST",
            KeySchema=[{"AttributeName": "PK", "KeyType": "HASH"}, {"AttributeName": "SK", "KeyType": "RANGE"}],
            AttributeDefinitions=[{"AttributeName": "PK", "AttributeType": "S"},
                                  {"AttributeName": "SK", "AttributeType": "S"}])
        yield


def test_one_vote_per_voter(table):
    for d in (1, -1, 1, -1):
        repo.cast_vote("BTC/KRW", "1h", d, "voter-a")
    repo.cast_vote("BTC/KRW", "1h", 1, "voter-b")
    assert repo.get_vote_summary("BTC/KRW", "1h") == {"bull": 1, "bear": 1}


def test_isolated_by_symbol_and_timeframe(table):
    repo.cast_vote("BTC/KRW", "1h", 1, "a")
    repo.add_comment("BTC/KRW", "1h", "hi", "a")
    assert repo.get_vote_summary("BTC/KRW", "4h") == {"bull": 0, "bear": 0}
    assert repo.get_comments("ETH/KRW", "1h") == []


def test_vote_summary_reads_every_page(table):
    """1MB를 넘겨 응답이 나뉘어도 전부 센다."""
    for i in range(12):
        item = repo.vote_item("BTC/KRW", "1h", 1, f"v{i}", "2026-01-01T00:00:00.000000Z")
        repo._db().put_item(TableName="test-social", Item={**item, "pad": {"S": "x" * 200_000}})
    first = repo._db().query(TableName="test-social", KeyConditionExpression="PK = :p",
                             ExpressionAttributeValues={":p": {"S": "BTC/KRW#1h"}})
    assert "LastEvaluatedKey" in first   # 실제로 페이지가 나뉘는 조건인지 확인
    assert repo.get_vote_summary("BTC/KRW", "1h") == {"bull": 12, "bear": 0}


def test_comments_newest_first_with_limit(table):
    for text in ("one", "two", "three"):
        repo.add_comment("BTC/KRW", "1h", text, "a")
    got = repo.get_comments("BTC/KRW", "1h", limit=2)
    assert [c["content"] for c in got] == ["three", "two"]
    assert got[0].keys() == {"content", "author_hash", "created_at"}


def test_iso_utc_is_fixed_width():
    kst = timezone(timedelta(hours=9))
    assert repo._iso_utc(datetime(2026, 10, 3, 9, 0, tzinfo=kst)) == "2026-10-03T00:00:00.000000Z"
    assert repo._iso_utc(datetime(2026, 10, 3, 0, 0)) == "2026-10-03T00:00:00.000000Z"


def test_migration_is_idempotent_and_keeps_newer_vote(table):
    path = Path(__file__).parent.parent / "scripts" / "migrate_rds_to_dynamodb.py"
    spec = importlib.util.spec_from_file_location("migrate", path)
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    base = {"symbol": "BTC/KRW", "timeframe": "1h", "created_at": "2026-10-03T09:00:00.5+09:00"}
    items = m.to_items({"votes": [{**base, "direction": 1, "voter_hash": "a"}],
                        "comments": [{**base, "id": i, "content": f"c{i}", "author_hash": "a"} for i in (1, 2)]})
    repo.cast_vote("BTC/KRW", "1h", -1, "a")   # 전환 후 사용자가 다시 투표한 상황
    assert m.load(items) == (2, 1)
    assert m.load(items) == (0, 3)
    assert repo.get_vote_summary("BTC/KRW", "1h") == {"bull": 0, "bear": 1}
    got = repo.get_comments("BTC/KRW", "1h")
    assert len(got) == 2 and got[0]["created_at"] == "2026-10-03T00:00:00.500000Z"
