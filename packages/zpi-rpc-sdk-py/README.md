# `zpi-rpc-sdk` (Python)

Zero-dependency Python 3.10+ client for `zpi --mode rpc` (JSONL RPC v1.1+).

## Usage

```python
from zpi_rpc_sdk import ZpiRpcClient

with ZpiRpcClient(binary="zpi", args=["--no-session"], cwd=".") as client:
    client.on_approval(lambda req: "allow_once" if req["capability"] == "filesystem.read" else "deny")
    client.set_plan_mode(True)
    state = client.get_state()
    print("Plan mode:", state["planMode"], "Tools:", state["tools"])
    result = client.prompt_and_wait("Summarize README.md")
    print(result.text)
```
