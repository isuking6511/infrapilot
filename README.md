# InfraPilot

## Overview

| 항목 | 내용 |
|---|---|
| 서비스 | 차트 분석 기법을 코드로 수식화해 업비트 KRW 종목 중 추천 종목 랭킹을 게시 |
| URL | https://pickboard.site |
| 목적 | 앱보다 **직접 설계한 클라우드 인프라를 운영**하는 것 |
| 기간 | 2026.04 ~ 운영 중, 1인 설계·구축·운영 |
| 진입 알고리즘 | v4 배포 중 (v8은 백테스트 성적이 낮아 보류), 설정값(`SetupConfig.engine`)으로 교체 가능 |
| 사용자 기능 | 랭킹·차트 조회, 익명 투표(종목·TF당 1인 1표), 댓글 |

**Key Metrics**

- 단일 노드 장애 약 15분 내 복구, 이후 재발 0건 (2026-11-28 swap 스래싱)
- Argo CD selfHeal: replicas 드리프트를 약 4초 내 git 상태로 복구, 서비스 무중단
- `git revert` 롤백 반영 약 8분 (merge → CI 빌드 → deploy 브랜치 → Argo CD 3분 폴링 → pull)

**Tech Stack**: AWS · Terraform · Ansible · K3s · Argo CD · GitHub Actions · FastAPI · Redis · DynamoDB · VictoriaMetrics · Loki · Grafana

---

## Architecture

![InfraPilot Architecture](docs/images/architecture.png)

| 계층 | 구성 요소 | 역할 |
|---|---|---|
| Edge | Route 53 | `pickboard.site` 도메인, Alias → CloudFront |
| Edge | CloudFront + ACM | TLS 종료, HTTP→HTTPS 리다이렉트, 캐시 끔 |
| Compute | K3s 노드 (t4g.small) | 단일 노드 클러스터, EIP 고정 |
| Compute | 모니터링 노드 (t4g.micro) | 클러스터 밖 관측 스택, Docker Compose |
| Workloads | Traefik | Ingress, Argo CD Application(Helm)으로 설치 |
| Workloads | web | FastAPI 대시보드·API, `/metrics` |
| Workloads | scanner | CronJob 15분, 업비트 수집·분석 → Redis |
| Workloads | Redis | 랭킹·캔들 캐시 |
| Workloads | Argo CD | deploy 브랜치 → 클러스터 동기화 |
| Workloads | Alloy | 메트릭·로그 수집 → 모니터링 노드 |
| Data | Redis | 재생성 가능한 분석 결과 (TTL, 영속화 끔) |
| Data | DynamoDB | 재생성 불가한 투표·댓글, 노드 IAM Role로만 접근 |
| Observability | VictoriaMetrics · Loki · Grafana | 메트릭 · 로그 · 대시보드, 알림 → Discord |
| CI/CD | GitHub Actions, ECR | 검사·빌드·푸시, 커밋 SHA 태그 이미지 |
| Access | SSM Session Manager | IAM 인증 노드 접속 |

---

## Tech Stack

| 계층 | 기술 | 버전·설정 |
|---|---|---|
| Cloud | AWS | ap-northeast-2, Ubuntu 24.04 arm64 AMI (Graviton) |
| IaC | Terraform | ≥ 1.10, AWS provider ~> 6.0, S3 backend + `use_lockfile` |
| Config Mgmt | Ansible | ansible-core 2.20.4, `community.general` 12.5.0, `ansible.posix` 2.1.0 |
| Container/Orchestration | K3s, Docker | K3s 단일 노드, Traefik chart 43.0.0 (v3.8.0), 앱 이미지 `python:3.12-slim` 멀티 스테이지 |
| GitOps/CI | GitHub Actions, Argo CD, Kustomize | OIDC, kubeconform 0.6.7, kustomize v5.4.3 |
| Observability | VictoriaMetrics, Loki, Grafana, Alloy | v1.118.0 · 3.5.1 · 12.0.2 · Helm |
| App | Python, FastAPI, ccxt | Python 3.12, `prometheus-client`로 `/metrics` |
| Data | Redis, DynamoDB | `redis:7-alpine`, 프로비저닝 5 RCU / 5 WCU |

---

## Infrastructure (AWS)

### Network

| 리소스 | 설정 | 이유 |
|---|---|---|
| VPC | `10.0.0.0/16`, DNS 지원·호스트네임 활성 | 단일 VPC |
| 퍼블릭 서브넷 | `10.0.1.0/24`(a), `10.0.2.0/24`(b), IGW 라우트 | K3s 노드·모니터링 노드는 a에 배치 |
| 프라이빗 서브넷 | `10.0.3.0/24`(a), `10.0.4.0/24`(b), 인터넷 경로 없음 | 현재 비어 있음 (RDS 제거 후 유지, 무료) |
| NAT | 없음 | 월 약 $14 절감 |
| 노드 SG | 80/tcp ← CloudFront prefix list, 443 닫음 | CloudFront 경유 트래픽만 오리진 도달 |
| 노드 SG | 22·6443/tcp ← `my_ip` | 관리용 |
| 모니터링 SG | 8428·3100/tcp ← 노드 SG만 | Alloy 전송 경로만 허용 |

### Edge

| 리소스 | 설정 | 이유 |
|---|---|---|
| Route 53 | `pickboard.site`, A·AAAA Alias → CloudFront, `prevent_destroy` | 가비아 구매 도메인의 NS를 위임, 실수로 존 삭제 방지 |
| ACM | us-east-1, DNS 검증 | CloudFront용 인증서는 us-east-1 필수 |
| CloudFront | PriceClass_200, IPv6, TLSv1.2_2021, 오리진 HTTP:80 | 인증서 발급·갱신을 AWS에 위임 |
| CloudFront 캐시 | `Managed-CachingDisabled` | 동적 API 위주 |
| CloudFront 오리진 요청 | `AllViewerAndCloudFrontHeaders-2022-06` | `CloudFront-Viewer-Address`로 사용자 IP 판별 |

### Compute

| 리소스 | 설정 | 이유 |
|---|---|---|
| K3s 노드 | t4g.small (ARM, 2GB), gp3 20GB, EIP | 단일 노드 비용 절감, 재시작해도 오리진 주소 유지 |
| K3s 노드 swap | swapfile 1GB, swappiness 10 | 메모리 여유 확보 |
| 모니터링 노드 | t4g.micro (1GB), gp3 20GB, 퍼블릭 IP | 장애 격리를 위해 클러스터 밖 배치 |
| 모니터링 노드 swap | swapfile 1GB, swappiness 10 | 1GB 노드 메모리 여유 확보 |
| ECR | `infrapilot-web` (web·scanner 공용), `scan_on_push`, 최근 3개만 보관 | 이미지 1개로 버전 일치, 저장 비용 억제 |
| AMI | `ignore_changes = [ami]` | 새 AMI 출시 때 노드가 교체되는 것 방지 |

### Data

| 리소스 | 설정 | 이유 |
|---|---|---|
| DynamoDB | `infrapilot-social`, 프로비저닝 5 RCU / 5 WCU, 삭제 보호 | 투표·댓글만 저장, 무료 한도 내 고정 용량 |
| DynamoDB 권한 | 노드 Role에 이 테이블의 `PutItem`, `Query`만 | DB 비밀번호 없이 최소 권한 |
| Redis | `redis:7-alpine`, maxmemory 80mb, `allkeys-lru`, 영속화 끔 | 재생성 가능한 캐시 |

### IAM

| 리소스 | 설정 | 이유 |
|---|---|---|
| GitHub OIDC 역할 | 신뢰 조건 `sub` = `repo:isuking6511/infrapilot:ref:refs/heads/main` | 장기 키 없이, main 브랜치만 |
| ECR push 정책 | 레포 1개 한정 7개 액션 + `GetAuthorizationToken`(리소스 `*`) | 최소 권한 (토큰 발급만 리소스 지정 불가) |
| K3s 노드 역할 | `AmazonEC2ContainerRegistryReadOnly`, `AmazonSSMManagedInstanceCore` | ECR pull, SSM 접속 |
| 모니터링 노드 역할 | `AmazonSSMManagedInstanceCore` | SSM 접속 |

---

## Kubernetes Workloads

| 이름 | 종류 | 역할 | 주요 설정 |
|---|---|---|---|
| web | Deployment | FastAPI 대시보드·API | replicas 1, 메모리 150Mi/250Mi, `/health` probe, 무중단 롤링(maxSurge 1) |
| web | Service | ClusterIP 8000 | Ingress(Traefik)로만 노출 |
| web | Pod 보안 | non-root | uid 1000, `allowPrivilegeEscalation: false`, `enableServiceLinks: false` |
| scanner | CronJob | 업비트 수집·분석 → Redis | `*/15`, `concurrencyPolicy: Forbid`, `backoffLimit: 1`, `activeDeadlineSeconds: 600` |
| scanner | 리소스 | web과 같은 이미지 | 메모리 150Mi/300Mi, 이력 성공·실패 각 3개, `ttlSecondsAfterFinished: 3600` |
| redis | Deployment + Service | 랭킹·캔들 캐시 | 메모리 50Mi/100Mi, TTL = 봉 주기 × 2 |
| web | Ingress | Traefik → web:8000 | host `pickboard.site` |
| traefik | Argo CD Application | Ingress 컨트롤러 | Helm chart 43.0.0, 메모리 64Mi/128Mi |
| infrapilot | Argo CD Application | 앱 매니페스트 동기화 | `deploy` 브랜치 `k3s/`, prune · selfHeal |
| argocd | Helm | GitOps 컨트롤러 | dex·notifications 비활성, applicationSet replicas 0, UI ClusterIP |
| alloy | Deployment (Helm) | 메트릭·로그 수집 | replicas 1, 메모리 64Mi/256Mi |

**Scanner 동작**

| 항목 | 내용 |
|---|---|
| 수집 | 업비트 KRW 전 종목, TF `1d`·`4h`·`1h`·`15m`, TF당 200봉, 확정봉만 |
| 분석 | `analysis_core.scan()` (순수 계산), BTC bias 반영, 합류 점수 ≥ 3.0 |
| 저장 | TF별 키 + TTL, 캔들은 TF별 상위 15종목만 |
| 실행 기록 | `scanner:last_run` (TTL 없음) |

---

## CI/CD Pipeline

```
PR → CI 5잡 → main merge → build-push (arm64 네이티브 러너)
   → ECR push (OIDC, 태그 = 커밋 SHA)
   → deploy 브랜치에 kustomize edit set image 커밋
   → Argo CD가 deploy 브랜치 k3s/ 동기화 (prune · selfHeal)
```

| 잡 | 검사·동작 |
|---|---|
| `test` | `ruff check`, `pytest` |
| `terraform` | `fmt -check -recursive`, `init -backend=false`, `validate` |
| `ansible` | `ansible-playbook site.yaml --syntax-check` |
| `manifests` | kubeconform `-strict` (개별 파일 + `kustomize build` 결과) |
| `docker` | `Dockerfile.web` 빌드 검사 |
| `build-push` | main push 한정, 위 5잡 통과 후 실행. `ubuntu-24.04-arm`, OIDC, gha 캐시, `provenance: false` |
| GitGuardian | 시크릿 스캔 |

| 항목 | 내용 |
|---|---|
| 브랜치 보호 (ruleset) | PR 필수, 필수 status check 5개, force push·삭제 차단, bypass 없음 |
| 롤백 | `git revert` → merge → 같은 파이프라인 (반영 약 8분) |

---

## Observability

| 구분 | 구성 | 설정 |
|---|---|---|
| 메트릭 수집 | Alloy → VictoriaMetrics | kubelet `:10250/metrics/cadvisor` 직접 스크레이프, 60초, 6개 지표만 유지, TLS 검증 생략 |
| 메트릭 권한 | `alloy/rbac.yaml` | ClusterRole `nodes/metrics` get만 허용 |
| 메트릭 저장 | VictoriaMetrics v1.118.0 | 보관 15일, 메모리 limit 200m |
| 로그 | Alloy → Loki 3.5.1 | 전 파드 로그, 보관 7일, 메모리 limit 300m |
| 대시보드 | Grafana 12.0.2 | 127.0.0.1:3000 바인딩, SSM 포트포워딩으로 접속, 데이터소스 프로비저닝 |
| 알림 | Grafana 알림 규칙 3개 → Discord | 노드 메모리 85%, 파드 메모리 limit 90%, OOM |
| 앱 지표 | web `/metrics` | HTTP 요청·지연(라우트 템플릿 라벨), Redis 상태, 스캐너 마지막 성공 시각·소요·실패 수 |

![Argo CD selfHeal](docs/images/selfheal.png)

*replicas를 수동으로 2로 바꾼 뒤 Argo CD가 OutOfSync를 감지해 git 상태로 되돌리는 과정*

---

## Security

| 영역 | 조치 |
|---|---|
| CI 자격증명 | OIDC 임시 키, 신뢰 조건 `sub`를 main 브랜치로 제한 |
| IAM | ECR push는 레포 1개 한정, 노드는 역할 기반, 루트 액세스 키 미사용 |
| 데이터 접근 | DynamoDB는 노드 IAM Role로만 접근, 테이블 하나의 `PutItem`·`Query`만 허용, DB 비밀번호 없음 |
| 네트워크 | 오리진 80은 CloudFront prefix list만, 443 닫음, 모니터링 SG는 노드 SG에서만 8428·3100 |
| 변수 검증 | `my_ip`가 `0.0.0.0/0`이면 Terraform이 거부 |
| 노드 접근 | SSM Session Manager (IAM 인증), 비밀번호 로그인·root 로그인 차단, fail2ban |
| 노드 방화벽 | UFW 기본 deny, 22·80·443·6443만 허용, sysctl `tcp_syncookies=1` |
| 시크릿 | DB 접속 정보·`VOTE_SALT`는 K8s Secret 주입, 이미지·코드에 평문 없음 |
| 컨테이너 | non-root(uid 1000), 슬림 베이스, 멀티 스테이지 빌드, `allowPrivilegeEscalation: false` |
| Alloy RBAC | `nodes/proxy` 대신 `nodes/metrics`만 |
| 앱 입력 | 댓글 400자(DB 500자), 종목 검색 20자, 종목 코드 정규식 검증, SQL 파라미터 바인딩 |
| 앱 남용 방지 | Redis 고정 윈도우 rate limit: 투표 30회/분, 댓글 5회/분 (IP 해시 기준) |
| 개인정보 | 투표자 식별 = `sha256(ip + salt)`, 원본 IP 미저장 |
| 응답 | DB 장애 시 투표·댓글만 503, 내부 정보 미노출 |
| CORS | GET 한정 로컬 개발 오리진 화이트리스트 |
| 시크릿 스캔 | GitGuardian |

---

## Infrastructure as Code

**Terraform** (`infra/modules/`, 모듈 10개)

| 모듈 | 생성 리소스 |
|---|---|
| `vpc` | VPC, 퍼블릭·프라이빗 서브넷 각 2개, IGW, 라우트 테이블 |
| `security` | K3s 노드 SG와 인바운드 규칙 (CloudFront prefix list 포함) |
| `dynamodb` | 투표·댓글 테이블 (프로비저닝, 삭제 보호) |
| `ecr` | ECR 레포, 라이프사이클 정책 (최근 3개) |
| `compute` | K3s EC2, IAM 역할·인스턴스 프로파일, EIP |
| `monitoring` | 모니터링 EC2, SG, IAM 역할·인스턴스 프로파일 |
| `cicd` | GitHub OIDC Provider, Actions 역할, ECR push 정책 |
| `dns` | Route 53 호스티드 존, A·AAAA Alias |
| `edge` | ACM 인증서·DNS 검증, CloudFront 배포 |

**Ansible** (`infra/ansible/roles/`, 롤 6개, `--check --diff` 검증, 재실행 시 changed 0으로 멱등성 확인)

| 롤 | 대상 노드 | 하는 일 |
|---|---|---|
| `base-hardening` | K3s · 모니터링 | 기본 패키지 설치 |
| `k3s-install` | K3s | K3s 설치, Traefik 비활성, system.slice swap 차단, kubelet LimitedSwap |
| `network-config` | K3s | TCP sysctl, chrony, UFW, SSH 강화, fail2ban |
| `ecr-auth` | K3s | aws-cli 설치, 6시간마다 `ecr-secret` 갱신 systemd timer |
| `docker` | 모니터링 | Docker, compose 플러그인 설치 |
| `monitoring-stack` | 모니터링 | VictoriaMetrics · Loki · Grafana Compose 배포 |

---

## Troubleshooting

| 문제 | 해결 | 코드 위치 |
|---|---|---|
| 노드 메모리 고갈로 전체 중단 | swap 사용 주체 분리 (`MemorySwapMax=0`, `LimitedSwap`) | `infra/ansible/roles/k3s-install` |
| 메트릭 0건 (API 서버 프록시 경로, `nodes/proxy` 권한 부재로 403) | kubelet 직접 스크레이프 + `nodes/metrics`만 허용 | `alloy/rbac.yaml` |
| web CrashLoop (Service 링크가 주입한 `REDIS_PORT` 충돌) | `enableServiceLinks: false` | `k3s/web.yaml` |
| 첫 ECR push 실패 (`BatchGetImage`, `GetDownloadUrlForLayer` 누락) | 정책에 두 액션 추가 | `infra/modules/cicd` |
| CloudFront 뒤 사용자 IP 판별 불가 | `CloudFront-Viewer-Address`로 판별 | PR #26 |

---

## Design Decisions

| 결정 | 이유 |
|---|---|
| HTTPS는 CloudFront + ACM | 인증서 발급·갱신을 AWS에 맡기고, 노드에 cert-manager 파드를 늘리지 않음 |
| 노드 80은 CloudFront prefix list만 허용, 443 닫음 | CloudFront 우회 차단, TLS는 엣지에서 종료 |
| EIP로 노드 IP 고정 | 공인 IPv4 단가는 자동 할당과 같고, 재시작해도 오리진 주소가 안 바뀜 |
| NAT 제거 | 프라이빗 서브넷에 인터넷이 필요한 워크로드가 없음, 월 약 $14 절감 |
| CI 자격증명은 OIDC | 실행마다 임시 키, main 브랜치로 신뢰 조건 제한 |
| K3s 노드 1대 | 비용. 노드 장애 시 전체 중단은 알고 감수 |
| 저장소 분리: Redis / DynamoDB | 재생성 가능한 분석 결과는 캐시, 재생성 불가한 투표·댓글만 영속 |
| 투표·댓글은 RDS 대신 DynamoDB | 접근 패턴이 "종목+TF 조회"뿐이라 JOIN 불필요, 월 비용의 약 절반이던 RDS 제거, 비밀번호 대신 IAM Role |
| 관측 스택을 클러스터 밖 노드로 분리 | 앱 장애·메모리 압박 때 관측까지 같이 죽는 것 방지 |
| GitOps (deploy 브랜치 + Argo CD) | 클러스터 상태의 원본을 git으로 고정, selfHeal로 드리프트 복구 |
| scanner·web이 이미지 1개 공유 | 두 워크로드 버전이 항상 일치, ECR 레포 1개 |
| `analysis_core` 순수 계산 분리 | 같은 입력 → 같은 출력, 골든 테스트로 포팅 정확성 검증 |
| swap은 유지하고 사용 주체만 분리 | swap을 끄면 scanner 실행 구간에 OOM 위험 |
| kubelet은 직접 스크레이프 | API 서버 프록시 경로 대신 `nodes/metrics` 최소 권한만 필요 |
| 모든 인프라를 IaC로 | Terraform(AWS 리소스) + Ansible(노드 설정), 재현 가능 |

---

## Cost

| 항목 | 내용 |
|---|---|
| 월 비용 | 2026-12 예상 월 약 $40 (크레딧 적용 전, RDS 제거 전 기준) |
| RDS 제거 | 위 금액의 약 절반이던 RDS를 DynamoDB(무료 한도 내)로 대체 (2026-12-22) |
| 절감 | NAT Gateway 미사용 (월 약 $14) |

---

## Roadmap

| 항목 | 내용 |
|---|---|
| 관측 | Grafana 알림 규칙 프로비저닝(코드화) |
| 접근 | 노드 접근 Tailscale 전환 |
| 보안 | CI에 Trivy 이미지 스캔 |

---

## Repository Structure

```
infrapilot/
├─ infrapilot/            # 운영 코드 패키지
│  ├─ analysis_core/      # 순수 계산 엔진 (구조·합류·진입 계획·스캐너)
│  ├─ dashboard/          # FastAPI 웹·API, 정적 프론트
│  ├─ db/                 # 투표·댓글 스키마, repository
│  ├─ agents/             # 전략 해석
│  ├─ providers/          # 외부 LLM 연동
│  └─ strategies/         # 전략 정의
├─ scripts/               # scanner_job.py (CronJob 진입점), 스모크 스크립트
├─ tests/                 # pytest (골든·API·스캐너)
├─ research/              # 연구 자산 (배포 안 함): pine, backtest
├─ infra/                 # Terraform
│  ├─ modules/            # vpc, security, dynamodb, ecr, compute, monitoring, cicd, dns, edge ...
│  └─ ansible/            # 노드 설정 롤 6개
├─ k3s/                   # 앱 매니페스트 (Kustomize)
├─ argocd/                # Argo CD 설정, Application
├─ alloy/                 # Alloy Helm values, RBAC
├─ docs/                  # RUNBOOK, 이미지
├─ .github/workflows/     # CI/CD
├─ Dockerfile.web         # web·scanner 공용 이미지
└─ docker-compose.yaml    # 로컬 개발용 Redis·DynamoDB
```
