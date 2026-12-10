"""Detect free-provider address rotations and restart unresponsive tunnels."""
import json
import re
import time
import urllib.request

def endpoint_from_line(line):
    match=re.search(r'(?<![a-z0-9.-])([a-z0-9-]+\.(?:app\.lhr\.life|serveousercontent\.com))\b',line)
    return 'https://'+match.group(1) if match else None

def watch(process, endpoint, stopped):
    failures=0
    started=time.monotonic()
    while not stopped.wait(20) and process.poll() is None:
        url=endpoint()
        if not url:
            if time.monotonic()-started>60:
                process.terminate()
                return
            continue
        try:
            request=urllib.request.Request(url+'/health',headers={'Cache-Control':'no-cache','User-Agent':'stupidchat-health','serveo-skip-browser-warning':'true'})
            with urllib.request.urlopen(request,timeout=10) as response:
                if response.status!=200 or json.load(response).get('ok') is not True:raise ValueError()
            failures=0
        except Exception:
            failures+=1
            if failures>=3:
                if process.poll() is None:process.terminate()
                return
