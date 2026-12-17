# pgtop — top 스타일 PostgreSQL 쉘 모니터링 도구

이 문서는 pgtop의 요구사항과 설계 명세다. 구현은 이 문서를 기준으로 하고, 명세와 다르게 구현해야 할 이유가 생기면 먼저 사용자에게 확인한다.

---

## 1. 개요

- `top`처럼 한 화면에서 제자리 갱신되는 PostgreSQL 모니터링 도구.
- 산출물: **단일 실행 파일 `pgtop.sh`** (bash + psql만 사용, 추가 설치 없음).
- 위쪽 요약으로 "지금 이상이 있는지", 아래쪽 목록으로 "누가 원인인지"를 한 화면에서 판단할 수 있게 한다.

## 2. 고정된 결정 사항 (변경 금지)

| 항목 | 결정 |
|---|---|
| 지원 버전 | **PostgreSQL 17 이상**. 시작 시 `server_version_num < 170000`이면 에러 메시지 후 종료. 버전 분기는 17과 18의 카탈로그 차이를 처리하는 `set_version_sql` 한 곳에만 둔다 |
| 실행 위치 | **DB 서버 로컬에서만** 실행. 원격 지원·SSH 기능 없음 |
| 대상 DB | **DB 하나만** (접속한 DB = `current_database()`) |
| 권한 | **조회 전용**. cancel/terminate 등 DB를 변경하는 기능 없음 |
| pg_stat_statements | 대상 서버에 설치되어 있음. 단, 없을 때도 죽지 않고 해당 뷰에 안내 문구만 표시 |
| 화면 문구 | **영어** (한글은 2칸 폭이라 printf 정렬이 깨짐). 도움말·로그 메시지는 한글 허용 |

## 3. 실행 환경과 옵션

### 3.1 요구 사항
- bash 4.3 이상 (연관 배열, `coproc` 사용), psql 17 이상 클라이언트, `df`, `tput`, `less`
- 권장 실행 계정: **postgres OS 계정** (data 디렉터리가 0700이라 다른 계정은 `pg_wal` 심볼릭 링크를 따라갈 수 없음)
- DB 권한: `pg_monitor` role 멤버 또는 superuser

### 3.2 명령행 옵션 (getopts, 짧은 옵션)

```
pgtop.sh [-d db] [-U user] [-p port] [-h socket_dir]
         [-i interval] [-a archive_dir] [-w wal_dir]
         [-l log_file] [-b -n count] [--help]
```

| 옵션 | 변수 | 기본값 | 설명 |
|---|---|---|---|
| `-d` | `DB_NAME` | `$PGDATABASE` 또는 `postgres` | 대상 DB |
| `-U` | `DB_USER` | `$PGUSER` 또는 `postgres` | 접속 사용자 |
| `-p` | `DB_PORT` | `$PGPORT` 또는 `5432` | 포트 |
| `-h` | `DB_HOST` | 미지정 → **unix socket** | socket 디렉터리 또는 localhost만 허용 |
| `-i` | `INTERVAL` | `5` | 갱신 주기(초), 1–60 |
| `-a` | `ARCHIVE_DIR` | 없음 | 아카이브 디렉터리. **지정 권장** |
| `-w` | `WAL_DIR` | 자동 (`$DATA_DIR/pg_wal`을 `readlink -f`) | 비 postgres 계정으로 실행할 때 직접 지정 |
| `-l` | `LOG_FILE` | `~/.pgtop/pgtop.log` | 경고 로그 |
| `-b` | `BATCH` | off | batch 모드 (색상·커서 제어 없이 텍스트 출력) |
| `-n` | `BATCH_COUNT` | `1` | batch 모드 반복 횟수 |

- 우선순위: 명령행 옵션 > 환경 변수 > 설정 파일 > 기본값
- `DATA_DIR`은 옵션 없이 `SHOW data_directory`로 자동 결정
- 설정 파일 `~/.pgtoprc` (3단계): `KEY=VALUE` 형식만 허용. `source` 하지 말고 한 줄씩 파싱해서 허용된 키만 반영

### 3.3 세션 설정 (조회 전용 보장)

psql 실행 전에 환경 변수로 설정한다.

```bash
export PGAPPNAME=pgtop
export PGOPTIONS="-c default_transaction_read_only=on -c statement_timeout=5000 -c lock_timeout=1000"
```

pgtop 자신의 세션(`pg_backend_pid()`)은 모든 목록·집계에서 제외한다.

## 4. 시작 시 점검 (실패하면 메시지 출력 후 종료)

1. bash 버전 ≥ 4.3, `psql` 존재
2. DB 접속 성공
3. `server_version_num ≥ 170000`
4. **로컬 DB 확인**: `SHOW data_directory`로 얻은 경로가 이 서버에 존재해야 함. `postmaster.pid`를 읽을 수 있으면 4번째 줄(port)이 `SHOW port`와 일치하는지도 확인. 불일치 시 "로컬 DB가 아닙니다" 후 종료
5. 경고만 (종료 안 함):
   - `pg_monitor` 멤버도 superuser도 아니면 → 다른 세션 쿼리가 안 보일 수 있음
   - `ARCHIVE_DIR` 미지정 → archive 파일시스템은 `n/a`
   - `track_io_timing = off` → 평균 읽기 시간 `n/a`
   - 현재 DB에 `pg_stat_statements` 없음 → 5번 뷰 비활성

## 5. 화면 배치

권장 터미널 크기 100×30 이상. `t` 키로 요약 영역을 3줄로 접는 compact 모드 제공.

```
pgtop  db01:5432/mydb  PG 18.1 (primary)  up 23d 04:11   09:50:12   [5s]  READ-ONLY
Host : cpu 42% (usr 30 sys 8 iow 4%)  load 6.1/5.8/5.2 (16c)  mem 71% (avail 37G/128G)  swap 0%
Net  : in 1.2M/s  out 340K/s  (eth0)
Disk : data /pgdata 62% 310/500G   wal /pgwal 74%! 37/50G +1.2G/h   arch /pgarch 81%! ready 12 fail 0
Sess : db 142 (inst 180/500 36%)  act 12  idle 118  idle-tx 9!  wait 3  oldest xact 00:12:41!
Xact : commit 1,284/s  rollback 3/s  deadlock 0  temp 12MB/s  conflict 0
Tuple: ret 182k/s  fetch 9.1k/s  ins 420/s  upd 380/s  del 12/s
I/O  : hit 99.21%  read 6.3MB/s avg 0.42ms  write 2.1MB/s  WAL 4.2MB/s  ckpt timed 1 req 0
Repl : stby1 streaming 0.3s/2MB   stby2 catchup 41s!           xid age 312M (15%)
ALERT: wal fs 74% | arch fs 81% | idle-in-tx 9 | stby2 lag 41s
--[1:Sessions] 2:Locks 3:Tables 4:Repl/WAL 5:TopSQL 6:Size/Disk ---- sort: xact_age▼ ----
  PID  USER  DB    APP      CLIENT      STATE    WAIT            XACT   QRY    BLKBY  QUERY
 4123  app   mydb  api      10.0.1.21   active   Lock:tuple      02:11  02:10  3988   UPDATE orders SET st…
 3988  app   mydb  batch    10.0.1.30   idle-tx  Client:Read     12:41  12:40  -      SELECT … FOR UPDATE
 ...
q:quit 1-6:view s:sort f:filter i:idle +/-:interval p:pause v:query t:compact h:help
```

| 영역 | 줄 수 | 내용 |
|---|---|---|
| 헤더 | 1 | host:port/db, 버전, primary/standby, 가동 시간, 현재 시각, 주기, `READ-ONLY` |
| 요약 | 8 | Host, Net, Disk, Sess, Xact, Tuple, I/O, Repl |
| 경고 줄 | 1 | 임계치 넘은 항목만 색상 표시. 없으면 `OK` (초록) |
| 탭 바 | 1 | 현재 뷰, 정렬 기준 |
| 상세 목록 | 나머지 | 터미널 높이에 맞춰 행 수 자동 조절 |
| 키 안내 | 1 | 단축키 |

- 수치 옆 `!` 는 WARN(노랑), `!!` 는 CRIT(빨강). batch 모드에서는 색 없이 `!`/`!!`만.
- 첫 주기는 delta 기준값만 수집하므로 초당 값은 `--`로 표시.
- 숫자 표기: 1,000 단위 콤마 또는 k/M 접미사, 바이트는 B/K/M/G/T 자동 단위.

## 6. 요약 영역 지표 정의

> PG 17/18 카탈로그 컬럼명은 구현 전 반드시 `\d+ <view>`로 실제 서버에서 확인한다.

### 6.1 Host 줄 (OS)

| 항목 | 출처 | 계산 |
|---|---|---|
| cpu %, usr, sys, iowait | `/proc/stat` 첫 줄 (user nice system idle iowait irq softirq steal) | 직전 주기와의 차이. `cpu% = 1 - Δ(idle+iowait)/Δtotal`, `iow% = Δiowait/Δtotal` |
| load, 코어 수 | `/proc/loadavg`, `nproc` | 1분 load > 코어 수면 경고 |
| mem % | `/proc/meminfo` | `1 - MemAvailable/MemTotal` (page cache는 사용량에서 제외) |
| swap | `/proc/meminfo` | `(SwapTotal-SwapFree)/SwapTotal`. SwapTotal=0이면 `swap -` |

외부 명령(`top`, `vmstat`, `free`) 사용 금지. `/proc`만 읽는다.

**Net 줄** (Host 줄 바로 아래, 사용자 요청으로 추가): `/proc/net/dev`의 rx/tx bytes를 인터페이스 합산해 직전 주기와의 차이로 초당 in/out을 표시한다. `lo`, `veth*`, `docker*`, `br-*`, `virbr*`, VLAN(이름에 `.`), bond/bridge 구성원(`/sys/class/net/<if>/master`)은 중복 집계를 피하려고 제외. 임계치 없음, compact 모드에서는 숨김.

### 6.2 Disk 줄

| 대상 | 경로 | 추가 정보 |
|---|---|---|
| data | `DATA_DIR` | 사용률, 사용량/전체 |
| wal | `WAL_DIR` (기본: `readlink -f $DATA_DIR/pg_wal`) | 증가 속도(+G/h), WAL 디렉터리 크기 `SELECT sum(size) FROM pg_ls_waldir()` |
| arch | `ARCHIVE_DIR` | `.ready` 개수 `SELECT count(*) FROM pg_ls_archive_statusdir() WHERE name LIKE '%.ready'`, `pg_stat_archiver.failed_count`의 증가분 |

- 사용률: `df -P -B1 <path>` → `used/(used+avail)` (df의 Use%와 같은 방식)
- 같은 마운트(df의 Filesystem 동일)를 공유하면 `wal (=data)`처럼 한 번만 표시
- `ARCHIVE_DIR` 미지정 → `arch n/a`, 경로 없음/읽기 불가 → `arch ERR` + 경고. `.ready`와 fail 수는 SQL이라 항상 표시
- **가득 차기까지 남은 시간**: 최근 5분 (시각, 사용량) 샘플을 링버퍼로 보관 → 증가 속도 → `avail/rate`. 24시간 이내면 `full in ~3h` 표시 및 경고
- `pg_ls_waldir()`는 디렉터리 스캔이므로 30초에 한 번만 조회

### 6.3 Sess 줄

```sql
-- 현재 DB 기준
SELECT count(*),
       count(*) FILTER (WHERE state = 'active'),
       count(*) FILTER (WHERE state = 'idle'),
       count(*) FILTER (WHERE state IN ('idle in transaction','idle in transaction (aborted)')),
       count(*) FILTER (WHERE wait_event_type = 'Lock'),
       coalesce(extract(epoch FROM max(now() - xact_start)), 0)
FROM pg_stat_activity
WHERE datname = current_database()
  AND backend_type = 'client backend'
  AND pid <> pg_backend_pid();
```
- 인스턴스 기준 `inst N/M`: 전체 client backend 수 / (`max_connections - superuser_reserved_connections - reserved_connections`)

### 6.4 Xact / Tuple 줄 (`pg_stat_database`, 현재 DB, 초당 delta)

`xact_commit, xact_rollback, deadlocks, temp_bytes, conflicts, tup_returned, tup_fetched, tup_inserted, tup_updated, tup_deleted, blks_read, blks_hit`

- 경과 시간은 DB의 `extract(epoch FROM clock_timestamp())`로 같은 쿼리에서 함께 가져와 사용

### 6.5 I/O 줄

| 항목 | 출처 | 범위 |
|---|---|---|
| hit % | `pg_stat_database` Δblks_hit / (Δblks_hit+Δblks_read) — **구간값** | 현재 DB |
| read MB/s, avg ms | `pg_stat_io` (object='relation') Σread_bytes, Σread_time/Σreads | 인스턴스 |
| write MB/s | `pg_stat_io` (object='relation') Σwrite_bytes | 인스턴스 |
| WAL MB/s | `pg_stat_wal.wal_bytes` | 인스턴스 |
| ckpt | `pg_stat_checkpointer` num_timed, num_requested (Δ) | 인스턴스 |

`track_io_timing=off`면 avg는 `n/a`.

PG 17에는 `read_bytes`/`write_bytes` 컬럼이 없으므로 `reads * op_bytes`, `writes * op_bytes`로 계산한다.

### 6.6 Repl 줄

- primary: `pg_stat_replication` — application_name, state, replay_lag, `pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn)`. standby가 여러 대면 한 줄에 들어가는 만큼 표시하고 나머지는 `+N more`
- standby (`pg_is_in_recovery()`): `now() - pg_last_xact_replay_timestamp()`, `pg_wal_lsn_diff(pg_last_wal_receive_lsn(), pg_last_wal_replay_lsn())`, `pg_stat_wal_receiver.status`
- xid age: `age(datfrozenxid)` (현재 DB), 2^31 대비 %

## 7. 하단 뷰 (숫자 키 1–6)

비활성 뷰의 쿼리는 실행하지 않는다 (현재 보는 뷰만 조회).

1. **Sessions (기본)**: PID, USER, DB, APP, CLIENT, STATE, WAIT(`wait_event_type:wait_event`), XACT(트랜잭션 경과), QRY(active면 `now()-query_start`, 아니면 `now()-state_change`), BLKBY(`pg_blocking_pids` 첫 값, 여러 개면 `3988+2`), QUERY
   - 쿼리 텍스트는 SQL에서 `left(regexp_replace(query, '\s+', ' ', 'g'), 500)`로 한 줄 처리 후 화면 폭에 맞춰 자름
   - 기본 정렬: XACT 내림차순. idle 세션은 기본 숨김 (`i`로 토글)
2. **Locks**: `pg_blocking_pids` 기반 재귀 블로킹 트리. 최상위 블로커부터 들여쓰기로 표시 (PID, STATE, XACT, 대기 락 종류, 대상 relation, QUERY)
3. **Tables**: `pg_stat_user_tables` — n_live_tup, n_dead_tup, dead 비율, last_(auto)vacuum, last_(auto)analyze, `total_vacuum_time + total_autovacuum_time` (PG 18 이상. PG 17에는 컬럼이 없어 `-`로 표시하고 정렬 항목에서도 제외). 진행 중인 vacuum은 `pg_stat_progress_vacuum` 진행률을 맨 위에 표시. 기본 정렬: n_dead_tup 내림차순
4. **Repl/WAL**: standby별 sent/write/flush/replay LSN, 각 lag, `pg_replication_slots` (active, wal_status, `pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)` 보존량), `pg_stat_wal`, `pg_stat_archiver` 상세
5. **TopSQL**: `pg_stat_statements` (현재 DB의 dbid만). (userid, queryid)를 키로 calls, total_exec_time, rows, shared_blks_read의 **구간 delta** 상위 N. 정렬: Δtotal_exec_time / Δcalls / 평균 시간
6. **Size/Disk**: 현재 DB 크기, 테이블·인덱스 크기 상위 N (`pg_total_relation_size`), tablespace별 위치(`pg_tablespace_location`)와 해당 마운트 df 사용률. 30초에 한 번만 조회

## 8. 단축키

| 키 | 기능 |
|---|---|
| `1`–`6` | 뷰 전환 |
| `s` / `S` | 정렬 컬럼 순환 / 방향 반전 |
| `f` | 필터 입력 (user, app, state 부분 일치). 빈 입력이면 해제 |
| `i` | idle 세션 표시 토글 |
| `+` / `-` | 갱신 주기 조정 (1–60초) |
| `p` | 일시정지/재개 |
| `v` | PID 입력 → 해당 세션 전체 쿼리를 `less`로 표시 (닫으면 복귀) |
| `t` | compact 모드 토글 |
| `h` | 도움말 |
| `q` | 종료 |

cancel/terminate 키는 **만들지 않는다**.

## 9. 경고와 로그

### 9.1 기본 임계치 (설정 파일로 변경 가능)

| 키 | 항목 | WARN | CRIT |
|---|---|---|---|
| `FS_WARN`/`FS_CRIT` | 파일시스템 (data/wal/arch/tablespace) | **70%** | 85% |
| `FS_ETA_WARN`/`FS_ETA_CRIT` | 가득 차기까지 남은 시간 | 24h | 3h |
| `CPU_WARN`/`CPU_CRIT` | CPU | 80% | 95% |
| `IOWAIT_WARN`/`IOWAIT_CRIT` | iowait | 20% | 40% |
| `MEM_WARN`/`MEM_CRIT` | 메모리 | 90% | 95% |
| – | swap 사용량 증가 | 증가 시 | – |
| – | load > 코어 수 | 초과 시 | – |
| `CONN_WARN`/`CONN_CRIT` | 연결 수 / 허용치 | 80% | 90% |
| `IDLETX_WARN` | idle in transaction 수 | 5 | – |
| `XACT_AGE_WARN`/`XACT_AGE_CRIT` | 가장 오래된 트랜잭션 | 5분 | 30분 |
| – | 블로킹된 세션 | 1개 이상 | – |
| `REPL_LAG_WARN`/`REPL_LAG_CRIT` | replay lag | 30초 | 300초 |
| – | 비활성 replication slot | 있으면 | wal_status=lost |
| `ARCH_READY_WARN` | `.ready` 개수 | 50 | – |
| – | archive 실패 | – | failed_count 증가 |
| – | 요청 checkpoint 증가 | 증가 시 | – |
| `DEAD_RATIO_WARN`/`DEAD_RATIO_CRIT` | 테이블 dead 비율 (n_live+n_dead > 1000) | 20% | 50% |
| `XID_AGE_WARN`/`XID_AGE_CRIT` | xid age (2^31 대비) | 50% | 75% |

### 9.2 로그 규칙
- **상태가 바뀔 때만** 기록. 경고 키별 이전 레벨을 연관 배열로 보관
  - `2026-12-09 09:50:12 [RAISE] WARN wal_fs 74%`
  - `2026-12-09 10:05:40 [CLEAR] wal_fs 68%`
  - 레벨 상승(WARN→CRIT)도 RAISE로 기록
- 시작/종료 시 `[INFO]` 한 줄
- 로그 디렉터리가 없으면 생성. 쓸 수 없으면 화면 헤더에 `LOG ERR` 표시하고 계속 실행

## 10. 구현 설계

### 10.1 psql 상주 연결 (coproc)
- `coproc PSQL { psql -X -q -A -t -F $'\x1f' -v ON_ERROR_STOP=0 -P null= ... 2>&1; }`
  - 구분자는 `|` 대신 **0x1F**(unit separator). 쿼리 텍스트에 `|`가 들어 있어도 파싱이 깨지지 않게 하기 위함
- 쿼리를 보낸 뒤 `\echo __PGTOP_END__`를 보내고, 이 마커가 나올 때까지 읽는다
- 읽기에 타임아웃(`read -t`)을 걸고, 응답이 없거나 coproc가 죽으면 헤더에 `DISCONNECTED` 표시 후 다음 주기에 재연결
- **트랜잭션을 열지 않는다** (autocommit 유지). 트랜잭션 안에서는 통계 스냅샷이 캐시되어 값이 갱신되지 않는다
- 한 주기의 PG 쿼리는 가능하면 하나의 왕복으로 묶는다 (요약용 쿼리 묶음 + 현재 뷰 쿼리)

### 10.2 delta 계산
- `declare -A PREV CUR`에 누적값과 측정 시각 보관 → `(CUR-PREV)/경과초`
- PG 값은 DB 시각, OS 값은 `/proc/uptime` 또는 `date +%s.%N` 기준
- 카운터가 줄어든 경우(통계 리셋, 재시작)는 해당 주기를 `--`로 표시하고 기준값만 갱신
- 소수 계산은 `awk`로 한 번에 처리 (매 값마다 프로세스를 띄우지 않도록 주의)

### 10.3 화면 렌더링
- 시작 시 `tput smcup`(대체 화면), `tput civis`(커서 숨김). 종료·시그널 시 반드시 `rmcup`, `cnorm` 복구 (`trap ... EXIT INT TERM`)
- 프레임 전체를 변수에 모은 뒤 `tput cup 0 0` 후 **한 번에 출력**, 각 줄 끝은 `tput el`, 마지막에 `tput ed`. `clear` 사용 금지 (깜빡임)
- 폭 자르기는 **색상 코드를 붙이기 전에** 수행 (ANSI 코드가 폭 계산을 망가뜨림)
- `SIGWINCH` 수신 시 `LINES`/`COLUMNS` 재계산 후 즉시 다시 그림

### 10.4 키 입력
- 주기 대기는 `sleep` 대신 `read -rsn1 -t <남은 시간>`. 키를 누르면 처리 후 남은 시간만큼 다시 대기 (키 입력 때마다 조회가 다시 돌지 않게)
- 단, 뷰 전환·정렬·필터 키는 즉시 다시 그린다 (뷰 전환은 해당 뷰 쿼리 1회 실행)
- `f`, `v`의 문자열 입력은 맨 아래 줄에서 받고, 그동안 갱신을 멈춘다

### 10.5 batch 모드
- 색상·커서 제어 없음. 헤더+요약+경고+현재 뷰 상위 20행을 출력하고 `-n`회 반복 후 종료
- 첫 회는 delta 기준값 수집만 하고 출력하지 않는다 (`-n 1`이어도 내부적으로 1주기 대기 후 출력)

### 10.6 코딩 규칙
- `shellcheck` 경고 0개를 유지
- `set -e`는 사용하지 않는다 (루프 안의 정상적인 비 0 종료가 프로그램을 끝내 버림). 대신 `set -u`와 명시적 에러 처리
- 파이프 뒤 `while read` 사용 금지 (subshell이라 변수 갱신이 사라짐). `while ...; done < <(...)` 또는 here-string 사용
- 숫자 비교 전 빈 값/비숫자 방어 (`[[ $v =~ ^[0-9]+$ ]]`)
- 함수 구성: `collect_*` (수집), `calc_*` (delta/판정), `render_*` (출력), `on_key` (입력)로 분리
- 파일 맨 위에 사용법과 버전(`PGTOP_VERSION`) 주석

## 11. 참고: 기존 스크립트에서 피해야 할 버그

기존 모니터링 스크립트 두 개가 있었다. 아래 문제들을 반복하지 않는다.

1. 반복 SQL 스크립트: `buffer_cache_hit_ratio_pct` 뒤 쉼표 누락, `snap1`에 없는 `blk_read_time`/`blk_write_time` 참조, `avg_blk_write_ms` 분모가 hit+read라 의미가 맞지 않음, SQL 안의 `pg_sleep(10)`으로 세션을 10초간 점유
2. 기존 모니터 스크립트:
   - `check_running_vacuum`의 `OR`에 괄호가 없어 `state='active'`가 analyze 조건에만 적용됨 → vacuum 진행은 `pg_stat_progress_vacuum` 사용
   - 파이프 뒤 `while read`(subshell) 사용
   - `[ "" -gt 80 ]` 같은 빈 값 비교 오류
   - 연결 수 기준이 고정값(80) → `max_connections` 대비 %로
   - 10초마다 같은 WARNING을 반복 기록 → 상태 변경 시에만 기록
   - 기본 로그 경로가 `/var/log` → 일반 계정은 쓸 수 없음
   - `clear` 사용으로 화면 깜빡임

## 12. 단계별 작업과 완료 기준

각 단계가 끝나면 사용자에게 결과를 보여 주고 확인받은 뒤 다음 단계로 넘어간다.

### 1단계 (MVP)
- 옵션 파싱, 세션 설정(3.3), 시작 시 점검(4장)
- coproc 연결과 재연결, delta 계산 기반
- 헤더, **Host 줄, Disk 줄**, Sess/Xact/Tuple/I/O/Repl 줄, 경고 줄
- Sessions 뷰 (정렬은 XACT 고정, `i` 토글)
- 키: `q`, `p`, `+`/`-`, `i`, `h`, `t`
- 상태 변경 로그
- **완료 기준**: 
  - shellcheck 통과
  - 아래 13장 시나리오 1–4에서 해당 경고가 화면과 로그에 한 번씩만 나타남
  - 터미널 크기를 바꿔도 화면이 깨지지 않음
  - Ctrl+C 후 터미널 커서와 화면이 정상으로 돌아옴

### 2단계
- Locks, Tables, Repl/WAL 뷰
- 정렬(`s`/`S`), 필터(`f`), 전체 쿼리 보기(`v`)
- **완료 기준**: 시나리오 3에서 Locks 뷰 트리가 블로커→대기자 순으로 표시, 시나리오 5에서 Tables 뷰에 dead 비율 경고

### 3단계
- TopSQL, Size/Disk 뷰
- batch 모드, `~/.pgtoprc` 설정 파일
- **완료 기준**: `pgtop.sh -b -n 3 > out.txt`가 색상 코드 없이 3회분 출력 (10.5절: 첫 기준값 수집은 출력하지 않고 `-n`회 출력), 설정 파일의 임계치 변경이 반영됨

## 13. 테스트 시나리오

`tests/` 디렉터리에 시나리오별 재현 스크립트를 만든다. 테스트 DB는 별도로 만들어 쓴다 (`createdb pgtop_test`).

1. **부하**: `pgbench -i -s 10` 후 `pgbench -c 10 -T 120` → commit/s, tuple/s, I/O 수치가 움직이는지
2. **idle in transaction**: psql 6개를 `BEGIN; SELECT 1;` 후 대기시킴 → idle-tx 경고 RAISE, 세션 종료 후 CLEAR
3. **블로킹**: 세션 A `BEGIN; UPDATE t SET ... WHERE id=1;`, 세션 B 같은 행 UPDATE → blocked 경고, BLKBY에 A의 PID
4. **파일시스템**: 테스트용 작은 파일시스템(loop device 또는 tmpfs)을 `-a`로 지정하고 `fallocate`로 70% 이상 채움 → arch fs WARN, 85% 이상 → CRIT
5. **dead tuple**: autovacuum을 끈 테이블에 대량 UPDATE → Tables 뷰 dead 비율 경고
6. **연결 끊김**: 실행 중 PG 재시작 → `DISCONNECTED` 표시 후 자동 재연결, delta는 `--`로 1주기 표시
