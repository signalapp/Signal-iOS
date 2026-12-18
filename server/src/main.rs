//! CLI 진입점. 의존성을 줄이려고 인자 파서를 직접 구현했다.
//!
//!   signalize-server serve            [--config PATH]
//!   signalize-server check-config     [--config PATH]
//!   signalize-server invite create    [--config PATH] [--uses N] [--days D] [--note TEXT]
//!   signalize-server invite list      [--config PATH]
//!   signalize-server invite revoke    [--config PATH] ID|CODE
//!   signalize-server account list     [--config PATH]
//!   signalize-server account delete   [--config PATH] ACI

use rusqlite::params;
use signalize_server::{
    app,
    config::Config,
    crypto,
    db::{self, Db},
    spawn_maintenance,
    state::AppState,
};
use std::{net::SocketAddr, path::PathBuf, process::ExitCode};

struct Args {
    positional: Vec<String>,
    config: Option<PathBuf>,
    uses: u32,
    days: u32,
    note: String,
}

fn parse_args() -> Result<Args, String> {
    let mut a = Args {
        positional: vec![],
        config: None,
        uses: 1,
        days: 7,
        note: String::new(),
    };
    let mut it = std::env::args().skip(1);
    while let Some(x) = it.next() {
        let mut val = |name: &str| it.next().ok_or_else(|| format!("{name} 값 누락"));
        match x.as_str() {
            "--config" | "-c" => a.config = Some(PathBuf::from(val("--config")?)),
            "--uses" => a.uses = val("--uses")?.parse().map_err(|_| "--uses 는 정수")?,
            "--days" => a.days = val("--days")?.parse().map_err(|_| "--days 는 정수")?,
            "--note" => a.note = val("--note")?,
            "-h" | "--help" => a.positional = vec!["help".into()],
            s if s.starts_with('-') => return Err(format!("알 수 없는 옵션 {s}")),
            _ => a.positional.push(x),
        }
    }
    Ok(a)
}

const HELP: &str = "signalize-server: 경량 메시지 중계 홈서버

명령:
  serve                     서버 실행
  check-config              설정 검사 후 종료
  invite create             초대 코드 발급 (--uses N, --days D, --note TEXT)
  invite list               초대 코드 목록 (코드 원문은 저장하지 않음)
  invite revoke ID|CODE     초대 폐기 (ID 는 invite list 의 8자리)
  account list              계정 목록
  account delete ACI        계정 삭제
공통 옵션: --config PATH (기본: 기본값만 사용, 환경변수 SIGNALIZE_BIND / SIGNALIZE_DB 로 덮어쓰기)";

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("오류: {e}");
            ExitCode::FAILURE
        }
    }
}

fn run() -> Result<(), String> {
    let args = parse_args()?;
    let cmd: Vec<&str> = args.positional.iter().map(String::as_str).collect();
    if matches!(cmd.as_slice(), [] | ["help"]) {
        println!("{HELP}");
        return Ok(());
    }
    let cfg = Config::load(args.config.as_deref())?;
    match cmd.as_slice() {
        ["serve"] => serve(cfg),
        ["check-config"] => {
            println!(
                "설정 OK. bind={} db={}",
                cfg.server.bind,
                cfg.storage.database_path.display()
            );
            Ok(())
        }
        ["invite", "create"] => {
            let db = Db::open(&cfg.storage.database_path)?;
            let code = crypto::new_invite_code();
            let hash = crypto::invite_hash(&code);
            let now = db::now_ms();
            let exp = now + args.days as i64 * 86_400_000;
            db.blocking(|c| Ok(c.execute("INSERT INTO invites (code_hash, uses_left, expires_at, created_at, note) VALUES (?1,?2,?3,?4,?5)", params![hash, args.uses, exp, now, args.note])?))
                .map_err(|_| "초대 코드 저장 실패")?;
            println!("{code}");
            eprintln!(
                "사용 가능 {}회, {}일 후 만료. 코드 원문은 다시 볼 수 없으니 지금 전달하세요.",
                args.uses, args.days
            );
            Ok(())
        }
        ["invite", "list"] => {
            let db = Db::open(&cfg.storage.database_path)?;
            let rows = db
                .blocking(|c| {
                    let mut st = c.prepare("SELECT hex(substr(code_hash,1,4)), uses_left, expires_at, note FROM invites ORDER BY created_at DESC")?;
                    let v = st.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?, r.get::<_, i64>(2)?, r.get::<_, String>(3)?)))?.collect::<Result<Vec<_>, _>>()?;
                    Ok(v)
                })
                .map_err(|_| "조회 실패")?;
            let now = db::now_ms();
            for (h, uses, exp, note) in rows {
                let state = if exp <= now {
                    "만료"
                } else if uses <= 0 {
                    "소진"
                } else {
                    "유효"
                };
                println!("{h}  남은횟수={uses}  상태={state}  메모={note}");
            }
            Ok(())
        }
        ["invite", "revoke", code] => {
            let db = Db::open(&cfg.storage.database_path)?;
            // invite list 가 보여주는 8자리 ID(해시 앞 4바이트 hex) 또는 코드 원문
            let is_id = code.len() == 8 && code.bytes().all(|b| b.is_ascii_hexdigit());
            let n = if is_id {
                let id = code.to_ascii_uppercase();
                db.blocking(move |c| {
                    Ok(c.execute(
                        "DELETE FROM invites WHERE hex(substr(code_hash,1,4))=?1",
                        [id],
                    )?)
                })
            } else {
                let hash = crypto::invite_hash(code);
                db.blocking(move |c| {
                    Ok(c.execute("DELETE FROM invites WHERE code_hash=?1", [hash])?)
                })
            }
            .map_err(|_| "삭제 실패")?;
            println!(
                "{}",
                if n > 0 {
                    "폐기함"
                } else {
                    "해당 코드 없음"
                }
            );
            Ok(())
        }
        ["account", "list"] => {
            let db = Db::open(&cfg.storage.database_path)?;
            let rows = db
                .blocking(|c| {
                    let mut st = c.prepare("SELECT a.aci, a.number, (SELECT COUNT(*) FROM devices d WHERE d.aci=a.aci), (SELECT COUNT(*) FROM messages m WHERE m.aci=a.aci) FROM accounts a ORDER BY a.created_at")?;
                    let v = st.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?, r.get::<_, i64>(2)?, r.get::<_, i64>(3)?)))?.collect::<Result<Vec<_>, _>>()?;
                    Ok(v)
                })
                .map_err(|_| "조회 실패")?;
            for (aci, number, devices, queued) in rows {
                println!("{aci}  {number}  장치={devices}  대기메시지={queued}");
            }
            Ok(())
        }
        ["account", "delete", aci] => {
            let db = Db::open(&cfg.storage.database_path)?;
            let aci = aci.to_string();
            let n = db
                .blocking(|c| Ok(c.execute("DELETE FROM accounts WHERE aci=?1", [aci])?))
                .map_err(|_| "삭제 실패")?;
            println!(
                "{}",
                if n > 0 {
                    "삭제함"
                } else {
                    "해당 계정 없음"
                }
            );
            Ok(())
        }
        _ => Err(format!("알 수 없는 명령. --help 참고\n\n{HELP}")),
    }
}

fn serve(cfg: Config) -> Result<(), String> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "info,tower_http=warn".into()),
        )
        .init();
    let db = Db::open(&cfg.storage.database_path)?;
    let bind = cfg.server.bind;
    if !bind.ip().is_loopback() {
        tracing::warn!(%bind, "루프백이 아닌 주소에 바인드합니다. TLS 를 제공하는 프록시/VPN 뒤인지 확인하세요");
    }
    let rt = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .map_err(|e| e.to_string())?;
    rt.block_on(async move {
        let state = AppState::new(cfg, db);
        spawn_maintenance(state.clone());
        let listener = tokio::net::TcpListener::bind(bind)
            .await
            .map_err(|e| format!("바인드 실패 {bind}: {e}"))?;
        tracing::info!(%bind, "signalize-server listening");
        axum::serve(
            listener,
            app(state).into_make_service_with_connect_info::<SocketAddr>(),
        )
        .with_graceful_shutdown(async {
            let _ = tokio::signal::ctrl_c().await;
            tracing::info!("shutting down");
        })
        .await
        .map_err(|e| e.to_string())
    })
}
