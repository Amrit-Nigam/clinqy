use crate::{ipc, onboard};
use clinqy_core::provider::Provider;
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::collections::HashSet;
use std::time::Duration;
use tao::dpi::LogicalSize;
use tao::event::{Event, WindowEvent};
use tao::event_loop::{ControlFlow, EventLoopBuilder};
use tao::platform::windows::IconExtWindows;
use tao::window::{Icon, WindowBuilder};
use tokio::sync::oneshot;
use wry::{WebContext, WebViewBuilder};

#[derive(Deserialize)]
#[serde(tag = "action", rename_all = "snake_case")]
enum Action {
    Run { model: bool, extension: bool, step: Option<Step> },
    Cancel,
    Finish,
}

#[derive(Clone, Deserialize, Eq, Hash, PartialEq, Serialize)]
#[serde(tag = "kind", content = "agent", rename_all = "snake_case")]
enum Step {
    App,
    Model,
    Agent(String),
    Extension,
}

impl Step {
    fn name(&self) -> &str {
        match self {
            Self::App => "Clinqy app",
            Self::Model => "Model",
            Self::Agent(agent) => onboard::AGENT_ROWS.iter().find(|entry| entry.0 == agent.as_str()).map_or(agent.as_str(), |entry| entry.1),
            Self::Extension => "Browser extension",
        }
    }

    fn progress(&self, status: Status, detail: &str) -> Progress {
        Progress::Step { step: self.clone(), name: self.name().into(), status, detail: detail.into() }
    }
}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
enum Status {
    Pending,
    Working,
    Ready,
    NeedsAction,
}

#[derive(Serialize)]
#[serde(tag = "event", rename_all = "snake_case")]
enum Progress {
    Step { step: Step, name: String, status: Status, detail: String },
    Finished { cancelled: bool },
}

enum SetupEvent {
    Action(Action),
    Progress(Progress),
}

pub fn show() -> anyhow::Result<()> {
    clinqy_windows::init_process();
    let runtime = crate::cli::rt();
    let event_loop = EventLoopBuilder::<SetupEvent>::with_user_event().build();
    let proxy = event_loop.create_proxy();
    let window = WindowBuilder::new()
        .with_title("Clinqy setup")
        .with_window_icon(Icon::from_resource(1, None).ok())
        .with_inner_size(LogicalSize::new(650, 610))
        .with_min_inner_size(LogicalSize::new(430, 440))
        .build(&event_loop)?;
    let mut context = WebContext::new(Some(clinqy_core::paths::local_dir().join("SetupWebView2")));
    let view = WebViewBuilder::with_web_context(&mut context)
        .with_html(include_str!("ui/web/installer-setup.html"))
        .with_ipc_handler(move |req| {
            if let Ok(action) = serde_json::from_str(req.body()) {
                let _ = proxy.send_event(SetupEvent::Action(action));
            }
        })
        .build(&window)?;
    let proxy = event_loop.create_proxy();
    let mut cancel = None::<oneshot::Sender<()>>;
    let mut busy = false;
    let mut steps = Vec::new();
    let mut ready = HashSet::new();

    event_loop.run(move |event, _, control| {
        let _ = &context;
        *control = ControlFlow::Wait;
        match event {
            Event::UserEvent(SetupEvent::Action(Action::Run { model, extension, step })) if !busy => {
                let selected = match step {
                    Some(step) if steps.contains(&step) && !ready.contains(&step)
                        && (step == Step::App || ready.contains(&Step::App)) => vec![step],
                    None if steps.is_empty() => {
                        steps = vec![Step::App, Step::Model];
                        steps.extend(onboard::installed_agents().into_iter().map(|agent| Step::Agent(agent.into())));
                        steps.push(Step::Extension);
                        for step in &steps {
                            let _ = proxy.send_event(SetupEvent::Progress(step.progress(Status::Pending, "")));
                        }
                        steps.clone()
                    }
                    _ => return,
                };
                busy = true;
                let (sender, receiver) = oneshot::channel();
                cancel = Some(sender);
                let proxy = proxy.clone();
                let model_ready = ready.contains(&Step::Model);
                runtime.spawn(async move {
                    let report = |progress| {
                        let _ = proxy.send_event(SetupEvent::Progress(progress));
                    };
                    let result = tokio::select! {
                        biased;
                        _ = receiver => Progress::Finished { cancelled: true },
                        _ = run(selected, model, extension, model_ready, &report) => Progress::Finished { cancelled: false },
                    };
                    report(result);
                });
            }
            Event::UserEvent(SetupEvent::Progress(progress)) => {
                if let Progress::Step { step, status: Status::Ready, .. } = &progress {
                    ready.insert(step.clone());
                }
                if matches!(&progress, Progress::Finished { .. }) {
                    busy = false;
                    cancel = None;
                }
                if let Ok(message) = serde_json::to_string(&progress) {
                    let _ = view.evaluate_script(&format!("window.reportProgress({message})"));
                }
            }
            Event::UserEvent(SetupEvent::Action(Action::Finish)) if !busy => *control = ControlFlow::Exit,
            Event::UserEvent(SetupEvent::Action(Action::Cancel))
            | Event::WindowEvent { event: WindowEvent::CloseRequested, .. } => {
                if let Some(sender) = cancel.take() {
                    let _ = sender.send(());
                } else if !busy {
                    *control = ControlFlow::Exit;
                }
            }
            _ => {}
        }
    });
}

async fn run(
    steps: Vec<Step>,
    model: bool,
    extension: bool,
    mut model_ready: bool,
    report: &(impl Fn(Progress) + Sync),
) {
    for step in steps {
        let show = |status, detail: &str| report(step.progress(status, detail));
        match &step {
            Step::App => {
                show(Status::Working, "Waiting for Clinqy to start.");
                if ipc::ensure_app().await.is_err() {
                    show(Status::NeedsAction, "Open Clinqy from the Start menu and retry.");
                    return;
                }
                show(Status::Ready, "Running");
            }
            Step::Model => model_ready = run_model(model, show).await,
            Step::Agent(agent) => run_agent(agent, show).await,
            Step::Extension => run_extension(extension && model_ready, show).await,
        }
    }
}

async fn run_model(model: bool, show: impl Fn(Status, &str)) -> bool {
    if !model {
        show(Status::NeedsAction, "Model test skipped. Enable the test and retry when you're ready.");
        return false;
    }
    show(Status::Working, "Checking the selected model.");
    let provider = Provider::current();
    match onboard::check_model(provider).await {
        onboard::ModelCheck::Ready(_) => {
            show(Status::Ready, &format!("{} answered.", onboard::short_name(provider)));
            true
        }
        onboard::ModelCheck::NeedsSetup(action) => {
            let action = if provider == Provider::Ollama {
                "Start Ollama and make sure the configured model is installed."
            } else {
                &action
            };
            show(Status::NeedsAction, action);
            false
        }
        onboard::ModelCheck::NoReply(_) => {
            let action = if provider.is_cli() {
                format!("{} didn't answer. Open it in a terminal, check that you're signed in, then retry.", onboard::short_name(provider))
            } else {
                "The model didn't answer. Check the model and connection settings in Clinqy, then retry.".into()
            };
            show(Status::NeedsAction, &action);
            false
        }
    }
}

async fn run_agent(agent: &str, show: impl Fn(Status, &str)) {
    show(Status::Working, "Connecting Clinqy.");
    match onboard::connect(agent).await {
        Ok(_) => show(Status::Ready, "Connected. Restart this agent to load Clinqy's tools."),
        Err(action) => {
            let detail = if matches!(agent, "claude" | "agy") {
                "Check the agent's MCP settings and retry. Use clinqy connect in a terminal to see the agent's response."
            } else {
                &action
            };
            show(Status::NeedsAction, detail);
        }
    }
}

async fn run_extension(auto: bool, show: impl Fn(Status, &str)) {
    show(Status::Working, "Checking for a connection.");
    if onboard::extension_connected().await {
        show(Status::Ready, "Connected.");
        return;
    }
    let supported = ["Google Chrome", "Microsoft Edge", "Brave"];
    let browser = clinqy_windows::apps::default_browser().filter(|name| supported.contains(&name.as_str()))
        .or_else(|| supported.into_iter().find(|name| {
            clinqy_windows::apps::find_running(name).is_some() || clinqy_windows::apps::find_installed(name).is_some()
        }).map(str::to_owned));
    if let Some(browser) = browser {
        let connected = if auto {
            show(Status::Working, &format!("Opening {browser}. Clinqy will use the mouse to load the extension."));
            let call = ipc::call("installer-extension", json!({ "browser": browser }), |_| {});
            let _ = tokio::time::timeout(Duration::from_secs(120), call).await;
            onboard::wait_for_extension().await
        } else {
            false
        };
        if connected {
            show(Status::Ready, "Connected.");
        } else {
            let folder = crate::setup::extension_dir()
                .map(|path| path.display().to_string())
                .unwrap_or_else(|| "the extension folder in your Clinqy installation".into());
            let page = match browser.as_str() {
                "Microsoft Edge" => "edge://extensions",
                "Brave" => "brave://extensions",
                _ => "chrome://extensions",
            };
            show(Status::NeedsAction, &format!(
                "Open {page}, turn on Developer mode, select Load unpacked, and choose {folder}. Then retry."
            ));
        }
    } else {
        show(Status::NeedsAction, "Open or install Chrome, Microsoft Edge, or Brave, then retry.");
    }
}
