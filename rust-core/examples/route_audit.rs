//! Prints how each spoken phrase (one per stdin line) is routed without a model.
//! `cargo run --example route_audit < phrases.txt`
use jarvis_core::{command_policy::prepare_command_plan, plan_after_model};
use std::io::BufRead;

fn main() {
    for line in std::io::stdin().lock().lines().map_while(Result::ok) {
        if line.trim().is_empty() { continue; }
        let prepared = prepare_command_plan(line.clone());
        let (branch, actions) = match prepared.actions {
            Some(actions) => (prepared.branch, actions),
            None => {
                let after = plan_after_model(prepared.text);
                (format!("MODEL then {}", after.branch), after.actions)
            }
        };
        let steps: Vec<_> = actions.iter().map(|a| a.description()).collect();
        println!("{line:<48} [{branch}] {}", steps.join(" | "));
    }
}
