#!/usr/bin/env python3
# Send one chat request to any OpenAI-compatible endpoint and print the timing and token counts.
# Usage: ask.py BASE_URL MODEL "prompt" [max_tokens]
import json
import sys
import time
import urllib.request

base, model, prompt = sys.argv[1], sys.argv[2], sys.argv[3]
max_tokens = int(sys.argv[4]) if len(sys.argv) > 4 else 80
body = {
    "model": model,
    "messages": [{"role": "user", "content": prompt}],
    "max_tokens": max_tokens,
    # Greedy decoding, so the same question gets the same answer on stage as in rehearsal.
    "temperature": 0,
    # Qwen3 thinks before answering by default; switch it off so answers stay short on stage.
    "chat_template_kwargs": {"enable_thinking": False},
}
req = urllib.request.Request(f"{base}/v1/chat/completions", json.dumps(body).encode(), {"Content-Type": "application/json"})
start = time.time()
resp = json.load(urllib.request.urlopen(req, timeout=120))
took = time.time() - start
usage = resp.get("usage", {})
cached = (usage.get("prompt_tokens_details") or {}).get("cached_tokens")
print(f"{took:.2f}s  prompt={usage.get('prompt_tokens')} cached={cached} answer_tokens={usage.get('completion_tokens')}")
print(resp["choices"][0]["message"]["content"].strip())
