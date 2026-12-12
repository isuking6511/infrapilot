# InfraPilot

**서비스: https://pickboard.site**

내 차트 분석 기법을 코드로 수식화해 업비트 KRW 종목 중 추천 종목을 올리는 서비스입니다.
목적은 앱보다 **직접 설계한 클라우드 인프라를 운영하는 것**에 있습니다.

## 한눈에

- 1인 구축·운영 (2026.04~)
- 단일 노드 장애 약 15분 내 복구, 재발 0건
- GitOps selfHeal 약 4초 ([캡처](docs/images/selfheal.png))

---

## 아키텍처

```mermaid
flowchart LR
    U[사용자] -->|HTTPS| CF[CloudFront<br/>ACM 인증서]
    R53[Route53<br/>pickboard.site] -.Alias.-> CF
    CF -->|HTTP :80<br/>CloudFront IP만 허용| EIP[EIP]

    subgraph VPC[VPC · ap-northeast-2]
      subgraph PUB[Public Subnet]
        EIP --> K3S
        subgraph K3S[K3s 노드 · t4g.small]
          TR[Traefik] --> ING[Ingress] --> WEB[web<br/>FastAPI]
          SC[scanner<br/>CronJob 15분] --> RD[(Redis)]
          WEB --> RD
          AL[Alloy]
          ARGO[ArgoCD]
        end
        MON[모니터링 노드 · t4g.micro<br/>VictoriaMetrics · Loki · Grafana]
      end
      subgraph PRI[Private Subnet]
        RDS[(RDS PostgreSQL)]
      end
      WEB -->|투표·댓글| RDS
      AL -->|메트릭 · 로그| MON
    end

    SC -->|시세 수집| UP[Upbit API]
```

| 구성 | 내용 |
|---|---|
| 진입 | Route53 → CloudFront(ACM, HTTP→HTTPS 리다이렉트, 캐시 끔) → 노드 80 |
| 클러스터 | K3s 단일 노드, Traefik(Ingress), ArgoCD |
| 앱 | `web`(FastAPI), `scanner`(CronJob, 15분마다 업비트 수집·분석 → Redis) |
| 데이터 | Redis: 랭킹·캔들(재생성 가능) / RDS PostgreSQL: 투표·댓글(재생성 불가), 프라이빗 서브넷 |
| 관측 | 클러스터 밖 모니터링 노드에 VictoriaMetrics·Loki·Grafana, 노드에서는 Alloy가 전송. Grafana 알림 → Discord |
| 접근 | SSM Session Manager (IAM 인증) |

## 배포 흐름 (GitOps)

```
PR → CI(test · terraform · ansible · manifests · docker) → main merge
   → arm64 이미지 빌드 → ECR push (OIDC, 장기 키 없음)
   → deploy 브랜치에 이미지 태그 커밋 (kustomize edit set image)
   → ArgoCD가 deploy 브랜치의 k3s/ 를 동기화 (prune · selfHeal)
```

| CI 잡 | 검사 |
|---|---|
| `test` | ruff, pytest (외부 의존성 없이 로컬과 같은 결과) |
| `terraform` | `fmt -check`, `validate` |
| `ansible` | `--syntax-check` |
| `manifests` | kubeconform `-strict` (개별 파일 + kustomize build 결과) |
| `docker` | `Dockerfile.web` 빌드 |

## 운영 중 해결한 문제

| 증상 | 원인 | 해결 | 코드 위치 |
|---|---|---|---|
| Discord 노드 메모리 알림 후 사이트·SSM 세션 무응답 (2026-11-28), 재부팅으로 약 15분 내 복구 | 메모리 부족에 따른 swap 스래싱 (`free`, `vmstat`, journal, `kubectl top`으로 확인) | swap은 유지(끄면 scanner 실행 구간 OOM 위험), 사용 주체 분리: system.slice `MemorySwapMax=0` + kubelet `LimitedSwap` | `infra/ansible/roles/k3s-install` |
| 메트릭 0건 | Alloy가 kubelet을 직접 스크레이프하는데 `nodes/metrics` 권한이 없어 403 | ClusterRole·Binding 추가 | `alloy/rbac.yaml` |
| web CrashLoop | Service 링크가 주입한 `REDIS_PORT='tcp://<ClusterIP>:6379'`를 `int(os.getenv("REDIS_PORT"))`가 받아 `ValueError` | `enableServiceLinks: false` | `k3s/web.yaml` (`enableServiceLinks: false`) |
| 첫 ECR push 권한 오류 | push 역할에 `ecr:BatchGetImage`·`ecr:GetDownloadUrlForLayer` 누락 | 두 권한 추가 | `infra/modules/cicd` |
| CloudFront 뒤 클라이언트 IP 판별 불가 | 앞단이 CloudFront가 되어 `request.client.host`가 사용자 IP가 아님 | origin request policy에 CloudFront 헤더 포함, `CloudFront-Viewer-Address`로 IP 판별 | PR #26 (`infra/modules/edge`, `infrapilot/dashboard/main.py`) |

## 인프라 코드

| 경로 | 내용 |
|---|---|
| `infra/` | Terraform (S3 backend, `use_lockfile`로 잠금) |
| `infra/modules/` | `vpc`, `security`, `compute`(EC2 + EIP), `dns`(Route53), `edge`(CloudFront + ACM), `rds`, `rds_security`, `ecr`, `cicd`(GitHub OIDC), `monitoring` |
| `infra/ansible/` | 노드 설정: `base-hardening`, `k3s-install`, `network-config`, `ecr-auth`, `docker`, `monitoring-stack` |
| `k3s/` | 앱 매니페스트 (Kustomize): web, scanner, redis, ingress |
| `argocd/` | ArgoCD 설정, Application (앱, Traefik) |
| `alloy/` | Alloy 설정 (메트릭·로그 수집) |
| `docs/RUNBOOK.md` | 배포·검증·철수 절차 |

## 주요 설계 결정

| 결정 | 이유 |
|---|---|
| HTTPS는 CloudFront + ACM | 인증서 발급·갱신을 AWS에 맡기고, 노드에 cert-manager 파드를 늘리지 않음 |
| 노드 80은 CloudFront prefix list만 허용, 443 닫음 | CloudFront 우회 차단. TLS는 엣지에서 종료 |
| EIP로 노드 IP 고정 | 공인 IPv4 단가는 자동 할당과 같고, 재시작해도 원본 주소가 안 바뀜 |
| NAT 제거, 프라이빗 서브넷은 RDS 전용 | 월 약 $14 절감 |
| CI 자격증명은 OIDC | 실행마다 임시 키, main 브랜치로 신뢰 조건 제한 |
| K3s 노드 1대 | 비용. 노드 장애 시 전체 중단은 알고 감수 |
