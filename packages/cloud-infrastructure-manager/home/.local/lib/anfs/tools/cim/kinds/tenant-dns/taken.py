"""Whether a PowerDNS behind its proxy takes this site's token: how many zones it has is said, or why not.
  taken.py <api> <token file> <certificate file>   (the token is read here, and in no argument or message)"""
import json
import ssl
import sys
import urllib.error
import urllib.request

api, token, certificate = sys.argv[1:]
try:
    with open(token) as f:
        key = f.readline().strip()
    ask = urllib.request.Request(f"{api}/api/v1/servers/localhost/zones", headers={"X-API-Key": key})
    with urllib.request.urlopen(ask, timeout=10, context=ssl.create_default_context(cafile=certificate)) as a:
        print(f"the DNS server at {api} takes this site's token ({len(json.load(a))} zones there)")
except urllib.error.HTTPError as e:
    sys.exit(f"the DNS server at {api} refuses this site's token: {e.code}" if e.code == 401 else f"the DNS server at {api} says {e.code}")
except (OSError, ValueError) as e:
    sys.exit(f"no answer from the DNS server at {api}: {getattr(e, 'reason', None) or e}")
