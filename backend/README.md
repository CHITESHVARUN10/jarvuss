# Command model

`models/intent-t5-small` holds the model that turns a spoken request into actions. The
app runs it in its own process through Rust, in `rust-core/src/native_intent.rs`.
Model files are not in Git. The packaging script copies them into the app when they are
here. Settings → Setup can also download a verified copy.

`JarvisBackend`, a small Rust helper built from `rust-core/src/bin/jarvis-backend.rs`,
offers the same model to developer tools on this Mac. Every request needs the private
token in Jarvis's data folder.

There is no Python here. Training and evaluation live in `training/`.
