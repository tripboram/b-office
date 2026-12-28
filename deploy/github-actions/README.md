# GitHub Actions 초안 (V1.3 A안) — `.github/workflows/` 에 아직 넣지 못한 이유

이 폴더에 있는 3개 파일이 V1.3 A안 워크플로의 **완성된 정의**다.

| 파일 | 옮길 위치 | 트리거 |
|---|---|---|
| `ci.yml` | `.github/workflows/ci.yml` | PR · dev/feature push |
| `deploy-staging.yml` | `.github/workflows/deploy-staging.yml` | dev push · 수동 |
| `deploy-production.yml` | `.github/workflows/deploy-production.yml` | 태그 `v1.3*` · 수동 |

## 왜 여기 두었나 (2026-12-11 실측)

`git push` 에서 GitHub 가 거부했다:

```
! [remote rejected] feature/v1.3a-executive-desk -> feature/v1.3a-executive-desk
  (refusing to allow a GitHub App to create or update workflow
   `.github/workflows/ci.yml` without `workflows` permission)
```

Pickle(GitHub App) 설치에는 **Workflows 권한**이 없다. 저장소 설정을 바꾸는 권한은 대표에게 있으므로,
워크플로 파일은 이 폴더에 두고 나머지 코드·문서·SQL 만 dev 에 올렸다.

## 옮기는 방법 (둘 중 하나)

**A. 대표가 GitHub 웹에서 옮긴다 (권장, 3분)**
1. 저장소 → `deploy/github-actions/ci.yml` 열기 → 오른쪽 위 연필(Edit)
2. 파일 경로를 `.github/workflows/ci.yml` 로 바꿔 커밋
3. `deploy-staging.yml` → `.github/workflows/deploy-staging.yml`
4. `deploy-production.yml` → `.github/workflows/deploy-production.yml`
5. Actions 탭에서 `ci` 가 한 번 도는지 확인

**B. Pickle 에 Workflows 권한을 준다**
GitHub → Settings → Applications → Pickle → Repository permissions → Workflows: Read and write.
그 뒤 벨라가 `git mv` 로 옮기고 push 하면 된다. (권한을 넓히는 일이라 대표 판단)

## 옮긴 뒤 대표가 할 설정

1. Settings → Environments → New environment `production`
   - **Required reviewers** = `tripboram`
   - "Allow administrators to bypass configured protection rules" **OFF**
2. (스테이징 자동 배포를 켤 때) Settings → Secrets and variables → Actions
   - `CLOUDFLARE_API_TOKEN`, `CLOUDFLARE_ACCOUNT_ID`
   - 비밀이 없으면 `deploy-staging` 의 배포 단계는 **skip** 되고 artifact 만 남는다(실패 아님).
3. (운영 배포 직전) Settings → Pages → Source = **GitHub Actions**

## 이 워크플로가 지키는 선

- `deploy-production` 은 `main` push 로 돌지 않는다(태그·수동만).
- 운영 배포 job 은 `environment: production` 을 쓰므로 **대표 승인 없이는 시작되지 않는다**.
- 어떤 워크플로에도 `service_role` 키·DB 비밀번호·대표 세션 토큰을 넣지 않는다.
- `check_env_isolation.py` 가 빌드 직후 환경 혼입을 검사하고, 실패하면 배포로 넘어가지 않는다.
