#!/usr/bin/env python3
"""Ask the local SenseNova-Loop-9B (oMLX server on 127.0.0.1:11434) about images. Usage: sensenova.py "prompt" img1 [img2 ...]"""
import base64, json, sys, urllib.request, subprocess, os, tempfile
prompt, imgs = sys.argv[1], sys.argv[2:]
content = [{"type": "text", "text": prompt}]
for p in imgs:
    # downscale to <= 1280 wide JPEG to keep image tokens sane
    tmp = tempfile.NamedTemporaryFile(suffix=".jpg", delete=False).name
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-y", "-i", p, "-vf", "scale='min(1280,iw)':-2", "-q:v", "3", tmp], check=True)
    b = base64.b64encode(open(tmp, "rb").read()).decode(); os.unlink(tmp)
    content.append({"type": "image_url", "image_url": {"url": "data:image/jpeg;base64," + b}})
req = {"model": "sensenova-loop-9b", "messages": [{"role": "user", "content": content}], "max_tokens": 900, "temperature": 0.2}
r = urllib.request.urlopen(urllib.request.Request("http://127.0.0.1:11434/v1/chat/completions", json.dumps(req).encode(), {"Content-Type": "application/json"}), timeout=600)
print(json.load(r)["choices"][0]["message"]["content"])
