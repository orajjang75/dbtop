# pgtop

**PostgreSQL 17 이상**을 위한 `top` 스타일 모니터링 도구입니다. 한 화면에서 제자리 갱신되며, bash 스크립트 하나로 되어 있습니다.
위쪽 요약으로 "지금 이상이 있는지"를, 아래쪽 목록으로 "누가 원인인지"를 바로 판단할 수 있습니다.

- 파일 하나: [`pgtop.sh`](pgtop.sh). bash와 `psql`만 있으면 되고 따로 설치할 것이 없습니다.
- **DB 서버 로컬에서** 실행합니다 (`/proc`, `df`, 데이터 디렉터리를 직접 읽습니다).
- **조회 전용**입니다. 세션을 cancel/terminate 하지 않으며 DB를 변경하지 않습니다.

```
pgtop  db01:5432/mydb  PG 18.1 (primary)  up 23d 04:11   09:50:12   [5s]  READ-ONLY
Host : cpu 42% (usr 30 sys 8 iow 4%)  load 6.1/5.8/5.2 (16c)  mem 71% (avail 37G/128G)  swap 0%
Net  : in 1.2M/s  out 340K/s  (eth0)
Disk : data /pgdata 62% 310G/500G   wal /pgwal 74%! 37G/50G +1.2G/h   arch /pgarch 81%! ready 12 fail 0
Sess : db 142 (inst 180/500 36%)  act 12  idle 118  idle-tx 9!  wait 3!  oldest xact 00:12:41!
Xact : commit 1,284/s  rollback 3/s  deadlock 0  temp 12M/s  conflict 0
Tuple: ret 182k/s  fetch 9.1k/s  ins 420/s  upd 380/s  del 12/s
I/O  : hit 99.21%  read 6.3M/s avg 0.42ms  write 2.1M/s  WAL 4.2M/s  ckpt(5m) timed 1 req 0
Repl : stby1 streaming 0.3s/2.0M   stby2 catchup 41s!/9.0M   xid age 312M (15%)
ALERT: wal fs 74% | arch fs 81% | idle-in-tx 9 | blocked 3 | stby2 lag 41s
--[1:Sessions] 2:Locks 3:Tables 4:Repl/WAL 5:TopSQL 6:Size/Disk ------- sort: xact_age desc ----
   PID USER     APP      CLIENT      STATE    WAIT                 XACT      QRY BLKBY  QUERY
  4123 app      api      10.0.1.21   active   Lock:tuple          02:11    02:10 3988   UPDATE orders SET st
  3988 app      batch    10.0.1.30   idle-tx  Client:Read         12:41    12:40 -      SELECT * FROM orders
q:quit 1-6:view s/S:sort f:filter v:query i:idle(off) +/-:intv p:pause t:compact h:help
```

수치 옆 `!`는 WARN(노랑), `!!`는 CRIT(빨강)입니다. batch 모드에서는 색 없이 `!` / `!!`만 표시합니다.

## 요구 사항

| | |
|---|---|
| 서버 | PostgreSQL **17 이상** (시작 시 점검). PG 17에서는 Tables 뷰의 `VAC TIME`만 `-`로 표시됩니다 |
| 실행 위치 | DB 서버에서 **postgres OS 계정**으로 실행하는 것을 권장합니다. data 디렉터리가 0700이라 다른 계정은 `pg_wal` 심볼릭 링크를 따라갈 수 없으므로, 그 경우 `-w`로 직접 지정합니다 |
| OS | Linux (`/proc/stat`, `/proc/meminfo`, `/proc/loadavg` 사용) |
| 쉘 | bash **4.3 이상** (RHEL/Rocky/Alma 8은 4.4). bash 5 미만에는 `EPOCHREALTIME`이 없어 시간 정밀도가 1초 단위로 떨어집니다 |
| 도구 | `psql`(서버와 같은 버전의 클라이언트 권장), `df`, `awk`, `sort`, `tput`, `less`, `nproc`, `readlink` |
| DB 권한 | `pg_monitor` role 멤버 또는 superuser |
| `pg_stat_statements` | 선택 사항. 없으면 TopSQL 뷰에 안내 문구만 표시합니다 |

권장 터미널 크기는 100x30 이상입니다.

## 빠른 시작

### 1. 실행 전: PGPASSWORD 설정

pgtop은 비밀번호를 묻지 않습니다(`psql -w`). DB가 비밀번호 인증(`scram-sha-256`, `md5`)을 쓰면 **`pgtop.sh`를 실행하기 전에
환경 변수 `PGPASSWORD`를 설정**해야 합니다. 설정하지 않으면 `cannot connect to the database: ... no password supplied`
오류로 종료합니다. peer/trust 인증이면 이 단계는 필요 없습니다.

```bash
sudo -iu postgres                               # 계정을 먼저 바꾼 뒤 설정 (sudo 는 환경 변수를 넘기지 않습니다)
read -rsp 'DB password: ' PGPASSWORD; echo      # 입력한 비밀번호가 화면과 history 에 남지 않습니다
export PGPASSWORD

./pgtop.sh -d mydb -U postgres -a /pgarch

unset PGPASSWORD                                # 사용이 끝나면 제거
```

`export PGPASSWORD='비밀번호'`처럼 바로 적어도 되지만, 비밀번호가 쉘 history에 남습니다.

매번 입력하기 번거로우면 대신 `~/.pgpass` 파일을 쓸 수 있습니다. `호스트:포트:DB:사용자:비밀번호` 형식으로 한 줄을 적고
권한을 `600`으로 설정합니다(unix socket 접속은 호스트를 `localhost`로 적습니다).

```
localhost:5432:mydb:postgres:비밀번호
```

```bash
chmod 600 ~/.pgpass
```

[`pgparam.sh`](pgparam.sh)도 같은 방법으로 접속합니다.

### 2. 실행

```bash
./pgtop.sh -d mydb -a /pgarch          # 대화형
./pgtop.sh -b -n 3 -i 5 > out.txt      # batch: 3회 출력, 일반 텍스트
./pgtop.sh --help
```

기본 접속은 unix socket입니다. 원격은 지원하지 않습니다. `-h`에는 socket 디렉터리 또는 `localhost`만 쓸 수 있고,
data 디렉터리가 이 서버에 없으면 시작 시 "not a local database" 오류로 종료합니다.

### socket 디렉터리 지정 (`-h`)

`-h`를 생략하면 psql이 컴파일 시 정해진 기본 위치의 socket을 씁니다. 배포판 패키지(RHEL 계열 rpm 등)는 보통
`/var/run/postgresql`, 소스로 빌드한 설치는 `/tmp`가 많습니다. 서버의 socket이 기본 위치가 아니면 직접 지정하세요.
`/`로 시작하는 절대 경로면 어떤 디렉터리든 쓸 수 있습니다.

```bash
psql -Atc "SHOW unix_socket_directories"   # 서버가 socket을 만드는 위치 (여러 개면 아무 곳이나 사용 가능)
ls /tmp/.s.PGSQL.*                         # socket 파일(.s.PGSQL.<포트>)이 실제로 있는지 확인

./pgtop.sh -h /tmp -d mydb                 # 옵션으로 지정
export PGHOST=/tmp                         # 또는 환경 변수 (PGHOST)
```

`~/.pgtoprc`에서는 `DB_HOST=/tmp`로 지정합니다. 디렉터리를 잘못 지정하면 `cannot connect to the database`로 종료합니다.
[`pgparam.sh`](pgparam.sh)의 `-h`도 같은 조건입니다.

## 옵션

```
pgtop.sh [-d db] [-U user] [-p port] [-h socket_dir]
         [-i interval] [-a archive_dir] [-w wal_dir]
         [-l log_file] [-b -n count] [--help]
```

| 옵션 | 기본값 | 설명 |
|---|---|---|
| `-d` | `$PGDATABASE` 또는 `postgres` | 대상 DB (DB 하나만 모니터링합니다) |
| `-U` | `$PGUSER` 또는 `postgres` | 접속 사용자 |
| `-p` | `$PGPORT` 또는 `5432` | 포트 |
| `-h` | unix socket | socket 디렉터리 또는 `localhost`만 허용 |
| `-i` | `5` | 갱신 주기(초, 1-60). 실행 중 `+` / `-`로 조정 |
| `-a` | 없음 | 아카이브 디렉터리. **지정을 권장**하며, 없으면 `arch` 파일시스템은 `n/a`로 표시 |
| `-w` | `readlink -f $DATA_DIR/pg_wal` | WAL 디렉터리. postgres OS 계정이 아니면 직접 지정 |
| `-l` | `~/.pgtop/pgtop.log` | 경고 로그 파일 |
| `-b` | off | batch 모드 (색상·커서 제어 없음) |
| `-n` | `1` | batch 모드에서 출력할 횟수 |

비밀번호는 묻지 않습니다(`psql -w`). 실행 전에 [`PGPASSWORD`를 설정](#1-실행-전-pgpassword-설정)하거나 `~/.pgpass`, peer/trust 인증을 사용하세요.

## 단축키

| 키 | 기능 |
|---|---|
| `1`-`6` | 뷰 전환: Sessions, Locks, Tables, Repl/WAL, TopSQL, Size/Disk |
| `s` / `S` | 정렬 컬럼 순환 / 방향 반전 (Sessions, Tables, TopSQL) |
| `f` | 필터 (Sessions: user/app/state 부분 일치, Tables: 이름 부분 일치). 빈 입력이면 해제 |
| `v` | PID를 입력하면 해당 세션의 전체 쿼리를 `less`로 표시 (닫으면 pgtop으로 복귀) |
| `i` | idle 세션 표시/숨김 (Sessions 뷰) |
| `+` / `-` | 갱신 주기 증가 / 감소 |
| `p` | 일시정지 / 재개 |
| `t` | compact 모드 (요약 3줄) |
| `h` | 도움말 |
| `q` | 종료 |

키를 눌러도 화면 전체 쿼리를 다시 돌리지 않고 갱신 타이머는 계속 흐릅니다. 뷰·정렬·필터 변경은 즉시 다시 그리며,
뷰를 전환하면 해당 뷰의 쿼리만 한 번 실행합니다.

## 요약 줄

| 줄 | 내용 |
|---|---|
| 헤더 | host:port/db, 서버 버전, primary/standby, 가동 시간, 현재 시각, 주기, 상태 플래그(`DISCONNECTED`, `PAUSED`, `LOG ERR`, `READ-ONLY`) |
| Host | CPU(usr/sys/iowait), load와 코어 수, 메모리(`1 - MemAvailable/MemTotal`), swap. `/proc`만 읽습니다 |
| Net | 네트워크 초당 수신(in)/송신(out) 바이트와 대상 인터페이스. `/proc/net/dev` 합계이며 `lo`, 가상 링크(`veth*`, `docker*`, `br-*`, `virbr*`), VLAN(`eth0.100`), bond/bridge 구성원은 중복 집계를 피하려고 제외합니다. 경고 임계치는 없고 compact 모드에서는 숨깁니다 |
| Disk | `data`, `wal`, `arch` 사용률(`df -P -B1`), WAL 시간당 증가량, 가득 차기까지 남은 시간, `.ready` 파일 수와 최근 아카이브 실패 수. `data`와 같은 파일시스템이면 `wal (=data)`처럼 한 번만 표시 |
| Sess | 현재 DB의 세션(active/idle/idle-in-tx/lock 대기), 인스턴스 연결 수 대비 허용치, 가장 오래된 트랜잭션 |
| Xact / Tuple | `pg_stat_database`(현재 DB)의 초당 delta |
| I/O | 구간 캐시 적중률, 읽기/쓰기 처리량과 평균 읽기 시간(`pg_stat_io`, `track_io_timing` 필요), WAL 속도, 최근 5분간 checkpoint |
| Repl | primary는 standby별 상태와 replay lag/뒤처진 바이트, standby는 수신 상태와 lag. xid age(2^31 대비) |
| ALERT | 임계치를 넘은 항목만 표시, 없으면 `OK` |

첫 주기는 delta 기준값만 수집하므로 초당 값은 `--`로 표시됩니다. 카운터가 줄어든 경우(통계 리셋, 재시작)도 그 주기는
`--`입니다. pgtop 자신의 세션은 모든 목록과 집계에서 제외됩니다.

## 뷰

1. **Sessions** (기본): PID, user, DB, app, client, state, wait event, XACT 경과, QRY 경과, `BLKBY`(첫 블로커, 여러 개면 `3988+2`), 쿼리. idle 세션은 기본 숨김입니다.
2. **Locks**: `pg_blocking_pids` 기반 재귀 블로킹 트리. 최상위 블로커부터 대기자를 들여써서 표시합니다 (state, 트랜잭션 경과, 대기 중인 락, relation, 쿼리).
3. **Tables**: `pg_stat_user_tables`의 dead 비율, 마지막 vacuum/analyze, 누적 vacuum 시간(PG 18 이상. PG 17에는 해당 통계가 없어 `-`). 진행 중인 vacuum은 진행률과 함께 맨 위에 표시합니다.
4. **Repl/WAL**: standby별 sent/write/flush/replay LSN과 lag, replication slot(active, `wal_status`, 보존 WAL), `pg_stat_wal`, `pg_stat_archiver`.
5. **TopSQL**: 현재 DB의 `pg_stat_statements`를 `(userid, queryid)`별 **직전 구간 delta**로 보여줍니다 (calls, 시간, 평균, rows, `shared_blks_read`). 뷰에 들어온 뒤 첫 샘플은 기준값입니다. pgtop 자신의 쿼리는 `/* pgtop */` 표식으로 구분해 제외합니다.
6. **Size/Disk**: DB 크기, 테이블스페이스(위치와 파일시스템 사용률), 큰 테이블·인덱스 상위. 30초에 한 번만 조회합니다.

지금 보고 있는 뷰의 쿼리만 실행합니다. 디렉터리를 스캔하는 쿼리(`pg_ls_waldir()`, 테이블스페이스 위치, dead 비율이 가장 나쁜
테이블)는 30초에 한 번 실행합니다.

## 경고

기본값은 `~/.pgtoprc`로 바꿀 수 있습니다(아래). `!` = WARN, `!!` = CRIT.

| 키 | 항목 | WARN | CRIT |
|---|---|---|---|
| `FS_WARN` / `FS_CRIT` | 파일시스템 사용률 (data, wal, arch, tablespace) | 70% | 85% |
| `FS_ETA_WARN` / `FS_ETA_CRIT` | 가득 차기까지 남은 시간(최근 5분 증가 속도 기준), 시간 단위 | 24 | 3 |
| `CPU_WARN` / `CPU_CRIT` | CPU | 80% | 95% |
| `IOWAIT_WARN` / `IOWAIT_CRIT` | iowait | 20% | 40% |
| `MEM_WARN` / `MEM_CRIT` | 메모리 | 90% | 95% |
| - | 최근 5분 안에 swap 사용량 증가 | 증가 시 | - |
| - | 1분 load가 코어 수 초과 | 초과 시 | - |
| `CONN_WARN` / `CONN_CRIT` | 연결 수 / 허용치 | 80% | 90% |
| `IDLETX_WARN` | idle in transaction 세션 수 | 5 | - |
| `XACT_AGE_WARN` / `XACT_AGE_CRIT` | 가장 오래된 트랜잭션(초) | 300 | 1800 |
| - | lock 대기 중인 세션 | 1개 이상 | - |
| `REPL_LAG_WARN` / `REPL_LAG_CRIT` | replay lag(초) | 30 | 300 |
| - | 비활성 replication slot / `wal_status = lost` | 있으면 | lost |
| `ARCH_READY_WARN` | `.ready` 파일 수 | 50 | - |
| - | 최근 5분간 아카이브 실패 | - | 있으면 |
| - | 최근 5분간 요청 checkpoint | 있으면 | - |
| `DEAD_RATIO_WARN` / `DEAD_RATIO_CRIT` | 테이블 dead 비율 (튜플 1000개 초과 테이블만) | 20% | 50% |
| `XID_AGE_WARN` / `XID_AGE_CRIT` | xid age (2^31 대비) | 50% | 75% |

standby에서는 수신을 모두 따라잡은 상태면 replay lag를 0으로 표시합니다. 한가한 primary에서 오경고가 나지 않게 하기 위해서입니다.

### 로그

경고는 **상태가 바뀔 때만** 기록하므로, 같은 문제가 계속되어도 로그가 쌓이지 않습니다.

```
2026-12-09 09:50:12 [RAISE] WARN wal_fs 74%
2026-12-09 09:55:40 [RAISE] CRIT wal_fs 88%
2026-12-09 10:05:40 [LOWER] WARN wal_fs 80%
2026-12-09 10:15:02 [CLEAR] wal_fs 68%
```

`RAISE`는 WARN에서 CRIT으로의 상승도 포함합니다. `LOWER`는 레벨이 내려갔지만 아직 경고 상태라는 뜻입니다. 시작/종료 시에는
`[INFO]` 한 줄을 남깁니다. 로그 디렉터리가 없으면 만들고, 쓸 수 없으면 헤더에 `LOG ERR`을 표시한 채 계속 실행합니다.

## 설정 파일

`~/.pgtoprc`에 `KEY=VALUE` 형식으로 한 줄씩 적습니다 ([`pgtoprc.example`](pgtoprc.example) 참고). 이 파일은 **source 하지
않습니다**. 한 줄씩 파싱해서 허용된 키만 반영하므로 명령 치환 등은 실행되지 않습니다. 알 수 없는 키나 잘못된 값은 경고를
출력하고 무시합니다.

허용 키: 위의 임계치 키, `INTERVAL`, `DB_NAME`, `DB_USER`, `DB_PORT`, `DB_HOST`, `ARCHIVE_DIR`, `WAL_DIR`, `LOG_FILE`.

우선순위: **명령행 > 환경 변수(`PGDATABASE`, `PGUSER`, `PGPORT`, `PGHOST`) > `~/.pgtoprc` > 기본값**.

## batch 모드

`-b`는 헤더, 요약, 경고 줄, Sessions 뷰 상위 20행을 색상·커서 제어 없이 출력합니다. 첫 주기는 기준값 수집만 하고 출력하지
않으므로, `-b -n 1`도 한 주기를 기다린 뒤 1회 출력하고 `-b -n 3`은 3회 출력합니다.

## 파라미터 점검 (pgparam.sh)

[`pgparam.sh`](pgparam.sh)는 실행 중인 서버의 파라미터를 조회해서 권장값과 나란히 비교한 표를 만듭니다. `pg_settings`만
읽으며 아무것도 변경하지 않습니다.

```bash
./pgparam.sh                      # 터미널 표
./pgparam.sh -x -v                # 확인이 필요한 항목만, 설명 포함
./pgparam.sh -f md  > report.md   # Markdown 보고서
./pgparam.sh -f csv > report.csv  # CSV (Excel에서 열기)
./pgparam.sh -m 128 -c 96         # RAM 128GB, CPU 96코어 기준으로 계산
```

권장값은 [`postgres/postgresql_parameter_detail.csv`](postgres/postgresql_parameter_detail.csv)에서 읽습니다
(분류, 파라미터, 권장값, 비고). 값을 바꾸려면 CSV만 고치면 됩니다. 단, 서버 사양에 따라 달라지는 아래 항목은 CSV 값 대신
이 서버의 RAM과 CPU 코어 수로 계산합니다.

| 파라미터 | 계산식 |
|---|---|
| `shared_buffers` | RAM / 4 |
| `effective_cache_size` | RAM × 0.75 |
| `work_mem` | (RAM − RAM/4) / (16 × CPU 코어 수) |
| `max_parallel_workers` | CPU 코어 수 |

계산한 메모리 값은 ±10% 이내면 `OK`로 봅니다(OS가 보고하는 RAM은 장착 용량보다 조금 작습니다).

| STATUS | 의미 |
|---|---|
| `OK` | 권장값과 일치 |
| `LOW` / `HIGH` | 숫자 값이 권장값보다 작음 / 큼 |
| `DIFF` | 설정이 다름 |
| `CHECK` | 환경마다 달라 직접 확인이 필요 (노드 이름, 아카이브 명령 등) |
| `N/A` | 이 서버에 없는 파라미터 (일반 PostgreSQL에서의 EPAS 전용 항목 등), 또는 이 서버에서 확인할 수 없는 OS 항목 |

`APPLY` 열은 변경을 반영하려면 무엇이 필요한지 보여줍니다: `restart`, `reload`, `PENDING`(이미 바꿨고 재시작 대기 중),
`sysctl`, `root`(OS 관리 작업), `reboot`.

옵션 `-d -U -p -h`는 pgtop과 같습니다. EPAS처럼 `psql` 경로가 다르면 `PSQL=/usr/edb/as17/bin/psql ./pgparam.sh -p 5444`처럼
지정합니다.

### OS 권고사항 점검

기본 실행은 DB 파라미터에 이어 **OS 설정**도 점검합니다. `-s`로 범위를 고를 수 있습니다.

```bash
./pgparam.sh                 # DB 파라미터 + OS
./pgparam.sh -s os -x -v     # OS 항목 중 확인이 필요한 것만, 설명 포함
./pgparam.sh -s db           # DB 파라미터만
```

| 구분 | 점검 항목 |
|---|---|
| 메모리·swap | `work_mem × max_connections`가 남는 메모리 이내인지, swap 8~16GB, `vm.swappiness=1` |
| 커널 파라미터 | `vm.overcommit_*`, `vm.dirty_*_bytes`, `vm.zone_reclaim_mode`, `kernel.numa_balancing`, `fs.file-max`, `net.*` |
| HugePages | `vm.nr_hugepages`(서버의 `shared_memory_size_in_huge_pages` 기준), `huge_pages=on`, THP `never` |
| 계정·디스크 | PGDATA 소유자·권한, XFS + `noatime`, pg_wal·로그·아카이브의 디스크 분리, pg_wal 크기(`max_wal_size`×2 이상), I/O scheduler, read-ahead |
| 리소스 리미트 | 실행 중인 postmaster의 nofile, nproc, core, `oom_score_adj`, `PG_OOM_ADJUST_*` |
| 서비스·보안 | PAM `pam_limits`, `RemoveIPC=no`, SELinux, firewalld, avahi-daemon, 기본 target, `NOZEROCONF`, bonding 모드 |
| hostname·시각·로케일 | hostname 규칙과 `/etc/hosts` 등록, 시간대, chronyd와 `leapsecmode slew`, `glibc-langpack-ko`, glibc 버전 |
| CPU·패키지 | tuned 프로파일, CPU governor, 필수 라이브러리, pgbackrest·pgbouncer |

postgres OS 계정으로 실행해야 데이터 디렉터리와 서버 프로세스를 확인할 수 있습니다. DB가 내려가 있어도 `-s os`는
동작하며, DB 정보가 필요한 항목만 `N/A`가 됩니다.

자동으로 확인하지 않는 것: 노드 간 일치 여부(UID/GID, glibc, `/etc/hosts`), 복제망 MTU ping 테스트, BIOS 전원 정책,
백업·아카이브 볼륨의 용량 산정.

## MySQL 모니터링 (mytop.sh)

`pgtop.sh`의 MySQL 8.0 이상 버전입니다. 화면 구성, 갱신, 경고, 로그 방식은 같고 DB 쪽만 다릅니다(`mysql` 클라이언트를
`coproc`으로 상주시킵니다). DB 서버 로컬에서만, 조회 전용(`transaction_read_only=ON`)으로 동작합니다.

```bash
export MYSQL_PWD='...'                  # 비밀번호는 묻지 않습니다. ~/.my.cnf 나 login path 도 사용할 수 있습니다
./mytop.sh -u mon -S /var/run/mysqld/mysqld.sock
./mytop.sh -b -n 3 -i 5 > out.txt       # batch
```

| 옵션 | 기본값 | 설명 |
|---|---|---|
| `-u` | `root` | 접속 사용자 |
| `-S` | `$MYSQL_UNIX_PORT` 또는 클라이언트 기본값 | unix socket 파일 (절대 경로) |
| `-h` | unix socket | `localhost`, `127.0.0.1`, `::1`만 허용 (TCP로 접속) |
| `-P` | `$MYSQL_TCP_PORT` 또는 `3306` | 포트 |
| `-d` | 전체 | Tables/Size 뷰에서 볼 스키마 (생략하면 시스템 스키마를 뺀 모든 스키마) |
| `-V` | `1` | 시작 뷰(1-6). batch 모드는 이 뷰를 출력합니다 |
| `-i`, `-l`, `-b`, `-n` | pgtop과 동일 | 갱신 주기, 로그 파일(`~/.mytop/mytop.log`), batch 모드 |

설정 파일은 `~/.mytoprc`(`KEY=VALUE`)이고 임계치 키는 pgtop과 같습니다(`HLL_WARN`/`HLL_CRIT`가 추가됨).

**필요한 권한**: `PROCESS`, `REPLICATION CLIENT`, `SELECT ON performance_schema.*`

```sql
CREATE USER 'mon'@'localhost' IDENTIFIED BY '...';
GRANT PROCESS, REPLICATION CLIENT ON *.* TO 'mon'@'localhost';
GRANT SELECT ON performance_schema.* TO 'mon'@'localhost';
GRANT SELECT ON sys.* TO 'mon'@'localhost';        -- Locks 뷰의 metadata lock 절(선택)
```

요약 줄은 Host, Net, Disk(data / binlog / tmp), Sess, Xact, Rows, I/O, Repl입니다.

| 줄 | 내용 |
|---|---|
| Sess | 연결 수/`max_connections`, 실행 중(`Threads_running`), sleep, **idle-tx**(트랜잭션을 연 채 대기), lock wait, 가장 오래된 트랜잭션 |
| Xact | `Questions`(qps), slow, commit/rollback(`Com_commit`/`Com_rollback`, autocommit 문장은 세지 않음), deadlock, 디스크 임시 테이블, history list length(`hll`) |
| Rows | InnoDB 읽기/삽입/수정/삭제 행 수 |
| I/O | 버퍼 풀 hit %(구간값), 데이터 읽기/쓰기 바이트, redo 쓰기, fsync, dirty 페이지 비율 |
| Repl | replica면 `SHOW REPLICA STATUS`(IO/SQL 스레드, 지연), source면 연결된 replica 목록. 복제가 멈추면 CRIT |

### 뷰와 키

| 키 | 뷰 | 내용 |
|---|---|---|
| `1` | Sessions | `performance_schema.threads` + `INNODB_TRX` + `data_lock_waits`. STATE(`active`/`sleep`/`idle-tx`), WAIT, XACT, QRY, BLKBY(행 잠금을 막고 있는 스레드 ID, 여러 개면 `15+2`). 기본 정렬은 오래된 트랜잭션 순이고 트랜잭션 없는 sleep 세션은 숨깁니다(`i`로 토글) |
| `2` | Locks | 행 잠금 대기 트리(최상위 blocker부터 들여쓰기, 대기 중인 잠금 종류와 테이블)와 metadata lock 대기(`sys.schema_table_lock_waits`) |
| `3` | Tables | 테이블 크기(DATA/INDEX), 테이블스페이스 안의 빈 공간(`DATA_FREE`)과 비율, 서버 시작 이후 읽기/쓰기 행 수. 100MB 이상 테이블은 FREE% 30%/60%에서 `!`/`!!` |
| `4` | Repl/Binlog | 복제 채널(IO/SQL 스레드, 지연, 소스 로그 위치, 마지막 오류), 연결된 replica, 현재 binlog 위치·GTID·주요 설정, binlog 파일 목록 |
| `5` | TopSQL | `events_statements_summary_by_digest`의 **구간 delta** 상위 N(호출 수, 시간, 평균, 검사/반환 행). 정렬: 총 시간 / 호출 수 / 평균 시간. mytop 자신의 문장은 제외 |
| `6` | Size/Disk | 스키마·테이블 크기 상위 10, data/binlog/tmp와 데이터 디렉터리 밖 InnoDB 테이블스페이스의 파일시스템 사용률. 30초에 한 번만 조회 |

`s`/`S` 정렬 순환·반전(Sessions, Tables, TopSQL), `f` 필터(Sessions: 사용자/호스트/상태/DB, Tables: 이름), `v` 세션 ID를 입력하면
그 세션의 문장 전체를 `less`로 표시(P_S가 보관하는 길이는 기본 1024바이트), `i` `+` `-` `p` `t` `h` `q`는 pgtop과 같습니다.
`-V 3`처럼 시작 뷰를 고를 수 있고 batch 모드는 그 뷰를 출력합니다.

주의할 점:
- Tables/Size 뷰는 `information_schema`가 계정이 권한을 가진 테이블만 보여 주므로, 대상 스키마에 `SELECT` 권한이 있어야 합니다
  (`GRANT SELECT ON mydb.* TO 'mon'@'localhost'`). 크기·행 수는 `information_schema_stats_expiry`(기본 86400초) 동안 캐시됩니다.
- Locks 뷰의 metadata lock 절은 `SELECT ON sys.*`가 필요합니다. 없으면 `n/a`로 표시하고 나머지는 정상 동작합니다.
- TopSQL에서 mytop 자신의 문장은 "기본 스키마가 없고 `SHOW`/`performance_schema`/`information_schema` 등을 읽는 문장"으로 가려냅니다.
  같은 모양의 문장을 기본 스키마 없이 실행하는 다른 클라이언트의 문장도 함께 가려질 수 있습니다.
- MariaDB는 지원하지 않습니다(시작 시 종료). MySQL 8.0 이상에서 확인했고(8.0, 8.4), 8.4의 replica 쪽 화면은 확인하지 못했습니다.

테스트: `tests/mytop_test.sh [8.0|8.4]`(Docker 필요)가 idle-in-tx, 행 잠금 체인, 여섯 개 뷰, 제한 권한 계정, 읽기 전용 세션을 확인합니다.

## Oracle 모니터링 (oratop.sh)

`pgtop.sh`의 Oracle Database 19c 이상 버전입니다. 화면 구성, 갱신, 경고, 로그 방식은 같고 DB 쪽만 다릅니다(`sqlplus`를
`coproc`으로 상주시킵니다). DB 서버 로컬에서만 동작하고, **SELECT 문만** 보냅니다(`sqlplus -R 3` 제한 모드라 `HOST`, `SPOOL`,
`@스크립트`도 쓸 수 없습니다). 라이선스가 필요한 진단·튜닝 팩 객체(ASH, AWR, `DBA_HIST_*`)는 쓰지 않습니다.

```bash
./oratop.sh                                    # oracle OS 계정에서: / AS SYSDBA (OS 인증)
export ORACLE_PWD='...'                        # 이름 있는 계정은 이 변수를 쓰거나 터미널에서 묻습니다 (명령행에는 두지 않습니다)
./oratop.sh -u mon -c //localhost:1521/pdb1    # PDB에 일반 계정으로
./oratop.sh -u mon -c //localhost:1521/pdb1 -b -n 3 > out.txt
```

| 옵션 | 기본값 | 설명 |
|---|---|---|
| `-u` | `/` | 접속 사용자. `/`는 OS 인증 |
| `-r` | 없음 | `AS` 역할: `sysdba`, `sysoper`, `sysbackup`, `sysdg`, `syskm`. `-u /`에 `-c`가 없으면 `sysdba` |
| `-c` | `$ORACLE_SID` 로컬 인스턴스 | 접속 식별자(`//localhost:1521/pdb1` 또는 tnsnames 별칭) |
| `-d` | 전체 | Tables/Size 뷰에서 볼 소유자(생략하면 Oracle 제공 스키마를 뺀 모든 스키마) |
| `-V` | `1` | 시작 뷰(1-6). batch 모드는 이 뷰를 출력합니다 |
| `-i`, `-l`, `-b`, `-n` | pgtop과 동일 | 갱신 주기, 로그 파일(`~/.oratop/oratop.log`), batch 모드 |

설정 파일은 `~/.oratoprc`(`KEY=VALUE`)이고 임계치 키는 pgtop과 같습니다(`TBS_WARN`/`TBS_CRIT`, `FRA_WARN`/`FRA_CRIT`,
`ARCH_PEND_WARN`/`ARCH_PEND_CRIT`, `STALE_WARN`/`STALE_CRIT`가 추가됨). 비밀번호는 설정 파일 키가 아닙니다.

**필요한 권한**: `CREATE SESSION`, `SELECT_CATALOG_ROLE` (V$와 DBA_ 뷰 조회). 데이터는 읽지 않습니다.

```sql
CREATE USER mon IDENTIFIED BY "...";
GRANT CREATE SESSION, SELECT_CATALOG_ROLE TO mon;
```

DB가 이 서버에서 돌고 있는지는 `V$INSTANCE.HOST_NAME`과 이 서버의 호스트명을 비교해서 확인합니다(다르면 종료).
CDB 루트에 접속하면 모든 PDB의 세션이 보이므로, 한 PDB만 보려면 `-c`로 그 PDB 서비스에 접속하세요.

요약 줄은 Host, Net, Disk, Sess, Xact, Rows, I/O, Repl입니다.

| 줄 | 내용 |
|---|---|
| Disk | data / redo / arch 디렉터리의 파일시스템 사용률과 증가 속도, 아카이브 대기 중인 redo 그룹 수(`pending`), 복구 영역(FRA) 파일시스템과 **quota 사용률**(회수 가능 공간 제외) |
| Sess | 사용자 세션 수, `PROCESSES` 대비 프로세스 수, active/inactive, **idle-tx**(트랜잭션을 연 채 INACTIVE), blocked, 가장 오래된 트랜잭션 |
| Xact | **aas**(평균 활성 세션 = DB time/초, `cpu`는 그중 DB CPU), commit/rollback, execute, hard parse, deadlock, 디스크 정렬 |
| Rows | logical/physical read, table scan으로 읽은 행, rowid 접근, 변경된 블록 |
| I/O | 버퍼 캐시 hit %(구간값), 읽기/쓰기 바이트와 IOPS, 평균 읽기 시간(`db file sequential/scattered read`), redo, `log file sync` 평균 |
| Repl | 대기(standby)면 apply/transport lag, primary면 standby를 가리키는 archive destination 상태(`ERROR`는 CRIT) |

테이블스페이스 사용률(최대 크기 기준, autoextend 포함)은 30초마다 확인해 경고합니다(UNDO는 표시만 하고 경고하지 않습니다).

### 뷰와 키

| 키 | 뷰 | 내용 |
|---|---|---|
| `1` | Sessions | 맨 위에 **Top 5 대기 이벤트**(`DB CPU` 포함: 이벤트, 총 대기 수, 시간, 평균 ms, 비율, 대기 클래스). 아래는 세션 목록: SID, SPID, USERNAME, PROGRAM, SRV, SERVICE, PGA, SQLID, BLKBY, OPN, E/T, XACT, STA(`ACT`/`INA`/`ITX`=idle-tx), STE(`CPU`/`WAI`), WAIT_CLASS, EVENT, W/T, 마지막에 SQL 텍스트. 터미널 폭이 좁으면 우선순위가 낮은 열부터 줄입니다 |
| `2` | Locks | `V$SESSION.BLOCKING_SESSION` 기반 블로킹 트리(최상위 blocker부터 들여쓰기, 대기 이벤트·대기 시간·대상 객체·SQL)와 열린 트랜잭션 목록(나이, undo 사용량) |
| `3` | Tables | 테이블 크기, 통계의 행 수, 마지막 통계 수집 이후 변경량(`MODS`, `MOD%`)과 통계 나이. 행 수 1000 이상이고 `MOD%`가 10%/50% 이상이면 `!`/`!!` (오래된 통계 신호) |
| `4` | Redo/DG | redo 그룹(상태, 아카이브 여부)과 시간당 로그 스위치 수, archive destination(상태, 오류, 갭), Data Guard 지연·프로세스, 복구 영역 사용량 |
| `5` | TopSQL | `V$SQLSTATS`의 **구간 delta** 상위 N(실행 수, 경과 시간, 평균, CPU, buffer gets, disk reads, 행). 정렬: 경과 시간 / 실행 수 / 평균 / CPU / gets / reads. oratop 자신의 문장은 `/*oratop*/` 표식으로 제외 |
| `6` | Size/Disk | 데이터파일·임시파일·redo 크기, data/redo/arch/FRA 파일시스템, 테이블스페이스 사용률, 소유자별·세그먼트별 크기 상위 10. 30초에 한 번만 조회 |

`e`는 Top 5 대기 이벤트를 인스턴스 시작 이후 누적 `(C)`과 직전 주기 이후 구간값 `(I)` 사이에서 바꿉니다(기본 누적).
`s`/`S` 정렬 순환·반전, `f` 필터(Sessions: 사용자/프로그램/머신/서비스/sql_id/상태, Tables: 이름), `v` SID를 입력하면 그 세션의 SQL 전체를
`less`로 표시, `i` 유휴 세션 토글, `b` 백그라운드 세션 토글, `+` `-` `p` `t` `h` `q`는 pgtop과 같습니다.

주의할 점:
- Tables/Size 뷰와 테이블스페이스 경고는 `DBA_` 뷰를 읽습니다. `SELECT_CATALOG_ROLE`이 없으면 시작할 때 경고하고 해당 화면은 비어 있습니다.
- `MODS`는 `DBA_TAB_MODIFICATIONS`에서 오는데, 데이터베이스가 약 15분마다 디스크로 내려쓰는 값이라 최신이 아닐 수 있습니다.
- 현재 인스턴스의 `V$` 뷰만 봅니다(RAC의 다른 인스턴스는 보지 않습니다). ASM 경로(`+DATA/...`)의 파일시스템 사용률은 표시하지 않습니다(`n/a`).
- 비밀번호에는 큰따옴표와 줄바꿈을 쓸 수 없습니다.
- Oracle 19.9(단일 인스턴스, non-CDB, Linux 컨테이너)에서 확인했고 NOARCHIVELOG/ARCHIVELOG 양쪽을 봤습니다. 확인하지 못한 것:
  CDB/PDB 접속, RAC, 실제 Data Guard(standby 쪽 지연 계산, primary의 standby 목적지), ASM, OS 인증(`-u /`), FRA 파일시스템 사용률 경고.
- 테스트는 oratop을 DB 컨테이너와 네트워크·PID 네임스페이스를 공유하는 Rocky Linux 8 클라이언트 컨테이너(Instant Client)에서 실행합니다
  (Oracle Linux 7 이미지의 bash가 4.2라서).

테스트: `tests/oratop_test.sh`(Docker 필요)가 idle-in-tx, 행 잠금 체인, 여섯 개 뷰와 Top 5 대기 이벤트, 제한 권한 계정, 로컬 DB 확인을 확인합니다.

## 안전장치

- 모든 세션은 `default_transaction_read_only=on`, `statement_timeout=5000`, `lock_timeout=1000`, `application_name=pgtop`으로 실행됩니다.
- 트랜잭션을 열지 않습니다(autocommit). 트랜잭션 안에서는 통계 스냅샷이 캐시되어 값이 갱신되지 않기 때문입니다.
- 상주 `psql` 연결 하나(bash `coproc`)를 모든 쿼리에 재사용하며, 한 주기의 쿼리는 한 번의 왕복으로 보냅니다. 연결이 끊기거나 응답이 없으면 헤더에 `DISCONNECTED`를 표시하고 다음 주기에 재연결합니다. 재연결 직후 한 주기는 delta가 `--`입니다.
- 종료, Ctrl+C, `SIGTERM`, 터미널 닫힘에서 터미널(대체 화면, 커서)을 복구하고 `psql` 프로세스를 정리합니다.
- 터미널 크기를 바꾸면 즉시 다시 그립니다. 글자 폭은 색상을 입히기 전에 자르며, 쿼리 텍스트의 비 ASCII 문자는 `?`로 표시해 2칸 폭 문자가 화면을 깨지 않게 합니다.

## 테스트

시나리오 스크립트는 [`tests/`](tests/)에 있습니다. DB 서버에서 postgres OS 계정으로 실행하며, 테스트용 DB를 따로 씁니다
(`createdb pgtop_test` 후 다른 터미널에서 `pgtop.sh -d pgtop_test` 실행).

| 스크립트 | 동작 | 기대 결과 |
|---|---|---|
| `scenario1_load.sh` | `pgbench` 부하 | commit/s, tuple/s, I/O 수치가 움직임 |
| `scenario2_idle_tx.sh` | 6개 세션을 idle in transaction으로 유지 | `idle-in-tx` RAISE 후 CLEAR |
| `scenario3_blocking.sh` | A가 행을 잡고, B는 A를, C는 B를 대기 | `blocked` 경고, `BLKBY`, Locks 뷰 3단계 트리 |
| `scenario4_fs.sh <dir> <pct>` | 작은 파일시스템을 채움 | `arch fs` 70%에서 WARN, 85%에서 CRIT |
| `scenario5_dead_tuple.sh` | autovacuum을 끄고 대량 UPDATE | Tables 뷰 dead 비율 경고 |
| `scenario6_reconnect.sh` | `pg_ctl restart` | `DISCONNECTED` 후 자동 재연결 |
| `test_batch_rc.sh` | batch 출력과 `~/.pgtoprc` | `ALL PASSED` 출력 |

코드는 `shellcheck` 경고 0개를 유지합니다.

```bash
shellcheck -x pgtop.sh tests/*.sh
```

## 한계

- PostgreSQL 17 이상, 로컬 전용, 한 번에 DB 하나, Linux 전용입니다.
- `pg_stat_statements`는 세션을 구분할 수 없어서, pgtop 자신의 쿼리는 `/* pgtop */` 표식 주석으로 알아봅니다. pgtop이 처음 실행되기 전에 이미 쌓인 통계(정규화된 텍스트가 같은 것)는 원래 텍스트를 유지하므로 제외되지 않습니다.
- Sessions 뷰는 현재 DB의 `client backend` 세션만 보여줍니다.
