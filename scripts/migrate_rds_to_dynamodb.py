"""RDS 덤프(JSON)를 DynamoDB로 옮기는 일회성 스크립트. RDS 제거 후 삭제 예정.

    python scripts/migrate_rds_to_dynamodb.py dump.json            # 건수만 확인 (dry-run)
    python scripts/migrate_rds_to_dynamodb.py dump.json --write

dump.json = {"votes": [{symbol, timeframe, direction, voter_hash, created_at}],
             "comments": [{id, symbol, timeframe, content, author_hash, created_at}]}

이미 있는 키는 건너뛴다 → 몇 번을 실행해도 결과가 같고, 전환 후 들어온 새 표를 옛 표로 덮어쓰지 않는다.
"""

import json
import sys
from datetime import datetime

from botocore.exceptions import ClientError

from infrapilot.db import repository as repo


def to_items(dump: dict) -> list[dict]:
    def ts(row):
        return repo._iso_utc(datetime.fromisoformat(row["created_at"]))

    votes = [repo.vote_item(v["symbol"], v["timeframe"], v["direction"], v["voter_hash"], ts(v))
             for v in dump["votes"]]
    # RDS의 id를 그대로 써서 재실행해도 같은 키가 나오게 한다(중복 댓글 방지).
    comments = [repo.comment_item(c["symbol"], c["timeframe"], c["content"], c["author_hash"], ts(c), f"rds{c['id']}")
                for c in dump["comments"]]
    return votes + comments


def load(items: list[dict]) -> tuple[int, int]:
    written = skipped = 0
    for item in items:
        try:
            repo._db().put_item(TableName=repo._table(), Item=item, ConditionExpression="attribute_not_exists(PK)")
            written += 1
        except ClientError as e:
            if e.response["Error"]["Code"] != "ConditionalCheckFailedException":
                raise
            skipped += 1
    return written, skipped


if __name__ == "__main__":
    with open(sys.argv[1], encoding="utf-8") as f:
        dump = json.load(f)
    items = to_items(dump)
    print(f"votes={len(dump['votes'])} comments={len(dump['comments'])}")
    if "--write" in sys.argv[2:]:
        print("written=%d skipped=%d" % load(items))
    else:
        print("dry-run: --write를 붙이면 저장")
