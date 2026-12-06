"""Stdlib-only JSONL RPC v1.1+ client for Zpi."""

from __future__ import annotations

import json
import queue
import subprocess
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Mapping, Sequence


class ZpiRpcError(RuntimeError):
    """Raised when Zpi RPC returns an error response or exits unexpectedly."""

    def __init__(self, message: str, code: str = "RpcError", command: str = "") -> None:
        super().__init__(message)
        self.code = code
        self.command = command


@dataclass
class PromptResult:
    response: dict[str, Any]
    turn_end: dict[str, Any] | None
    text: str
    events: list[dict[str, Any]] = field(default_factory=list)


class ZpiRpcClient:
    """Thread-safe zero-dependency client for `zpi --mode rpc`."""

    def __init__(
        self,
        binary: str | Path = "zpi",
        args: Sequence[str] = (),
        cwd: str | Path | None = None,
        env: Mapping[str, str] | None = None,
    ) -> None:
        self._binary = str(binary)
        self._args = list(args)
        self._cwd = str(cwd) if cwd is not None else None
        self._env = dict(env) if env is not None else None
        self._proc: subprocess.Popen[str] | None = None
        self._reader: threading.Thread | None = None
        self._lock = threading.Lock()
        self._write_lock = threading.Lock()
        self._next_id = 1
        self._pending: dict[str, queue.Queue[dict[str, Any] | Exception]] = {}
        self._listeners: list[Callable[[dict[str, Any]], None]] = []
        self._approval_handler: Callable[[dict[str, Any]], str] | None = None
        self._closed = False

    def __enter__(self) -> ZpiRpcClient:
        self.start()
        return self

    def __exit__(self, *_exc: Any) -> None:
        self.close()

    def start(self, init_params: dict[str, Any] | None | bool = None) -> dict[str, Any] | None:
        if self._proc is not None:
            raise ZpiRpcError("Client already started", code="AlreadyStarted")
        argv = [self._binary, "--mode", "rpc", *self._args]
        self._proc = subprocess.Popen(
            argv,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            cwd=self._cwd,
            env=self._env,
            bufsize=1,
        )
        self._closed = False
        self._reader = threading.Thread(target=self._read_loop, name="zpi-rpc-reader", daemon=True)
        self._reader.start()

        if init_params is False:
            return None
        params = (
            init_params
            if isinstance(init_params, dict)
            else {
                "client": {"name": "zpi-rpc-sdk-py", "version": "0.1.0"},
                "capabilities": {"approval": True, "turnEvents": True, "errorCodes": True},
            }
        )
        return self.initialize(**params)

    def _read_loop(self) -> None:
        proc = self._proc
        assert proc is not None and proc.stdout is not None
        try:
            for raw_line in proc.stdout:
                line = raw_line.rstrip("\r\n")
                if not line:
                    continue
                try:
                    frame = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if not isinstance(frame, dict):
                    continue
                if frame.get("type") == "response":
                    req_id = frame.get("id")
                    with self._lock:
                        waiter = self._pending.pop(req_id, None) if isinstance(req_id, str) else None
                    if waiter is not None:
                        waiter.put(frame)
                    continue

                # Asynchronous event
                with self._lock:
                    listeners = list(self._listeners)
                    approval_cb = self._approval_handler
                for cb in listeners:
                    try:
                        cb(frame)
                    except Exception:
                        pass
                if frame.get("type") == "approval_request" and approval_cb is not None:
                    threading.Thread(
                        target=self._handle_approval,
                        args=(approval_cb, frame),
                        daemon=True,
                    ).start()
        finally:
            self._closed = True
            err = ZpiRpcError("zpi rpc process closed", code="ProcessExited")
            with self._lock:
                waiters = list(self._pending.values())
                self._pending.clear()
            for waiter in waiters:
                waiter.put(err)

    def _handle_approval(self, handler: Callable[[dict[str, Any]], str], req: dict[str, Any]) -> None:
        decision = "deny"
        try:
            chosen = handler(req)
            if chosen in ("allow_once", "allow_session", "deny"):
                decision = chosen
        except Exception:
            decision = "deny"
        try:
            self.approval_response(str(req["requestId"]), decision)
        except Exception:
            pass

    def on_event(self, callback: Callable[[dict[str, Any]], None]) -> Callable[[], None]:
        with self._lock:
            self._listeners.append(callback)

        def unsubscribe() -> None:
            with self._lock:
                if callback in self._listeners:
                    self._listeners.remove(callback)

        return unsubscribe

    def on_approval(self, handler: Callable[[dict[str, Any]], str] | None) -> None:
        with self._lock:
            self._approval_handler = handler

    def request(self, command: str, params: dict[str, Any] | None = None, timeout: float = 30.0) -> Any:
        proc = self._proc
        if proc is None or proc.stdin is None or self._closed:
            raise ZpiRpcError("RPC process is not running", code="NotRunning", command=command)
        waiter: queue.Queue[dict[str, Any] | Exception] = queue.Queue(maxsize=1)
        with self._lock:
            req_id = f"py_{self._next_id}"
            self._next_id += 1
            self._pending[req_id] = waiter
        payload = {"id": req_id, "type": command}
        if params:
            payload.update(params)
        encoded = json.dumps(payload, separators=(",", ":")) + "\n"
        try:
            with self._write_lock:
                proc.stdin.write(encoded)
                proc.stdin.flush()
        except OSError as exc:
            with self._lock:
                self._pending.pop(req_id, None)
            raise ZpiRpcError(str(exc), code="WriteFailed", command=command) from exc

        try:
            result = waiter.get(timeout=timeout)
        except queue.Empty as exc:
            with self._lock:
                self._pending.pop(req_id, None)
            raise ZpiRpcError(f"RPC command '{command}' timed out", code="Timeout", command=command) from exc

        if isinstance(result, Exception):
            raise result
        if not result.get("success", False):
            raise ZpiRpcError(
                str(result.get("error", "RPC command failed")),
                code=str(result.get("error_code", "RpcError")),
                command=str(result.get("command", command)),
            )
        return result.get("data")

    def initialize(
        self,
        *,
        client: dict[str, Any] | None = None,
        capabilities: dict[str, Any] | None = None,
    ) -> dict[str, Any]:
        params: dict[str, Any] = {}
        if client is not None:
            params["client"] = client
        if capabilities is not None:
            params["capabilities"] = capabilities
        return self.request("initialize", params)

    def get_state(self) -> dict[str, Any]:
        return self.request("get_state")

    def abort(self) -> None:
        self.request("abort")

    def prompt(
        self,
        message: str,
        *,
        images: list[dict[str, str]] | None = None,
        streaming_behavior: str | None = None,
    ) -> dict[str, Any]:
        params: dict[str, Any] = {"message": message}
        if images is not None:
            params["images"] = images
        if streaming_behavior is not None:
            params["streamingBehavior"] = streaming_behavior
        return self.request("prompt", params)

    def steer(self, message: str) -> dict[str, Any]:
        return self.request("steer", {"message": message})

    def approval_response(self, request_id: str, decision: str) -> dict[str, Any]:
        return self.request("approval_response", {"requestId": request_id, "decision": decision})

    def get_models(self) -> dict[str, Any]:
        return self.request("get_models")

    def set_model(self, model: str, provider: str | None = None) -> dict[str, Any]:
        params: dict[str, Any] = {"model": model}
        if provider is not None:
            params["provider"] = provider
        return self.request("set_model", params)

    def set_thinking_level(self, level: str) -> dict[str, Any]:
        return self.request("set_thinking_level", {"level": level})

    def new_session(self) -> dict[str, Any]:
        return self.request("new_session")

    def resume_session(self, path: str) -> dict[str, Any]:
        return self.request("resume_session", {"path": path})

    def list_sessions(self) -> dict[str, Any]:
        return self.request("list_sessions")

    def get_messages(self, *, include_system: bool | None = None, limit: int | None = None) -> dict[str, Any]:
        params: dict[str, Any] = {}
        if include_system is not None:
            params["includeSystem"] = include_system
        if limit is not None:
            params["limit"] = limit
        return self.request("get_messages", params)

    def compact(self, focus: str | None = None) -> dict[str, Any]:
        return self.request("compact", {"focus": focus} if focus is not None else {})

    def get_tree(self, before: str | None = None) -> dict[str, Any]:
        return self.request("get_tree", {"before": before} if before is not None else {})

    def switch_branch(self, target_id: str, *, summarize: bool = False) -> dict[str, Any]:
        return self.request("switch_branch", {"targetId": target_id, "summarize": summarize})

    def get_stats(self) -> dict[str, Any]:
        return self.request("get_stats")

    def set_plan_mode(self, enabled: bool) -> dict[str, Any]:
        return self.request("set_plan_mode", {"enabled": enabled})

    def get_todos(self) -> dict[str, Any]:
        return self.request("get_todos")

    def rewind(self, *, target: str | None = None, branch: bool = False) -> dict[str, Any]:
        params: dict[str, Any] = {}
        if target is not None:
            params["target"] = target
        if branch:
            params["branch"] = True
        return self.request("rewind", params)

    def export_session(self, path: str | None = None) -> dict[str, Any]:
        return self.request("export_session", {"path": path} if path is not None else {})

    def list_subagents(self) -> dict[str, Any]:
        return self.request("list_subagents")

    def prompt_and_wait(
        self,
        message: str,
        *,
        images: list[dict[str, str]] | None = None,
        streaming_behavior: str | None = None,
        timeout: float = 120.0,
    ) -> PromptResult:
        events: list[dict[str, Any]] = []
        text_chunks: list[str] = []
        done = threading.Event()
        terminal: dict[str, Any] | None = None

        def collect(ev: dict[str, Any]) -> None:
            nonlocal terminal
            events.append(ev)
            ev_type = ev.get("type")
            if ev_type == "provider_event":
                inner = ev.get("event")
                if isinstance(inner, dict) and isinstance(inner.get("text_delta"), str):
                    text_chunks.append(inner["text_delta"])
            elif ev_type in ("turn_end", "agent_settled") and terminal is None:
                terminal = ev
                done.set()

        unsub = self.on_event(collect)
        try:
            resp = self.prompt(message, images=images, streaming_behavior=streaming_behavior)
            if isinstance(resp, dict) and resp.get("disposition") in ("handled", "steered"):
                return PromptResult(response=resp, turn_end=None, text="".join(text_chunks), events=events)
            deadline = time.monotonic() + timeout
            while not done.is_set():
                if self._closed:
                    raise ZpiRpcError("Process exited before turn settled", code="ProcessExited")
                rem = deadline - time.monotonic()
                if rem <= 0:
                    raise ZpiRpcError("Timed out waiting for turn end", code="Timeout")
                done.wait(timeout=min(0.1, rem))
            return PromptResult(response=resp, turn_end=terminal, text="".join(text_chunks), events=events)
        finally:
            unsub()

    def close(self, timeout: float = 5.0) -> None:
        proc = self._proc
        if proc is None:
            return
        self._proc = None
        try:
            if proc.stdin and not proc.stdin.closed:
                proc.stdin.close()
        except OSError:
            pass
        try:
            proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait(timeout=2.0)
        if self._reader is not None:
            self._reader.join(timeout=2.0)
            self._reader = None
