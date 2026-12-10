//! One atomic PostgreSQL statement accepts immutable usage IDs and adds
//! their deltas. Replays and duplicate IDs cannot inflate the totals.

pub(crate) const UPSERT_USAGE_BATCHES: &str = r#"
WITH pending AS MATERIALIZED (
    SELECT DISTINCT ON (id) id, bucket
    FROM jsonb_to_recordset($1::jsonb) AS upload(id uuid, bucket jsonb)
    ORDER BY id
), accepted AS (
    INSERT INTO jarvis_usage_batches (id)
    SELECT id FROM pending ORDER BY id
    ON CONFLICT (id) DO NOTHING RETURNING id
)
INSERT INTO jarvis_usage_stats (
    day, talk_secs, sessions, chars_dictated, tokens_prompt_est,
    tokens_completion_est, copies, commands_run, commands_failed, time_saved_secs
)
SELECT day, SUM("talkSecs"), SUM(sessions), SUM("charsDictated"),
       SUM("tokensPromptEst"), SUM("tokensCompletionEst"), SUM(copies),
       SUM("commandsRun"), SUM("commandsFailed"), SUM("timeSavedSecs")
FROM accepted
JOIN pending USING (id)
CROSS JOIN LATERAL jsonb_to_record(bucket) AS delta(
    day date, "talkSecs" float8, sessions int, "charsDictated" int,
    "tokensPromptEst" int, "tokensCompletionEst" int, copies int,
    "commandsRun" int, "commandsFailed" int, "timeSavedSecs" float8
)
GROUP BY day ORDER BY day
ON CONFLICT (day) DO UPDATE SET
    talk_secs = jarvis_usage_stats.talk_secs + EXCLUDED.talk_secs,
    sessions = jarvis_usage_stats.sessions + EXCLUDED.sessions,
    chars_dictated = jarvis_usage_stats.chars_dictated + EXCLUDED.chars_dictated,
    tokens_prompt_est = jarvis_usage_stats.tokens_prompt_est + EXCLUDED.tokens_prompt_est,
    tokens_completion_est = jarvis_usage_stats.tokens_completion_est + EXCLUDED.tokens_completion_est,
    copies = jarvis_usage_stats.copies + EXCLUDED.copies,
    commands_run = jarvis_usage_stats.commands_run + EXCLUDED.commands_run,
    commands_failed = jarvis_usage_stats.commands_failed + EXCLUDED.commands_failed,
    time_saved_secs = jarvis_usage_stats.time_saved_secs + EXCLUDED.time_saved_secs
"#;
