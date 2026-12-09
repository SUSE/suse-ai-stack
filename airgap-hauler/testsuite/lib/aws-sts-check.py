"""Checks that the AWS credentials in the environment are accepted (STS GetCallerIdentity).

Read-only: no AWS resource is created or changed. Standard library only (SigV4 by hand), so the
testsuite needs no AWS CLI. Credentials come from AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY,
AWS_SESSION_TOKEN (optional) and AWS_REGION; nothing secret is printed.
Exit status: 0 accepted, 1 rejected (reason printed), 2 could not check.
"""
import datetime
import hashlib
import hmac
import os
import re
import sys
import urllib.error
import urllib.request


def sign(key, msg):
    return hmac.new(key, msg.encode(), hashlib.sha256).digest()


def main():
    try:
        access, secret = os.environ["AWS_ACCESS_KEY_ID"], os.environ["AWS_SECRET_ACCESS_KEY"]
        region = os.environ["AWS_REGION"]
    except KeyError as missing:
        print(f"missing {missing} in the environment", file=sys.stderr)
        return 2
    token = os.environ.get("AWS_SESSION_TOKEN", "")
    host = f"sts.{region}.amazonaws.com"
    query = "Action=GetCallerIdentity&Version=2011-06-15"
    now = datetime.datetime.now(datetime.timezone.utc)
    amzdate, datestamp = now.strftime("%Y%m%dT%H%M%SZ"), now.strftime("%Y%m%d")

    headers = {"host": host, "x-amz-date": amzdate}
    if token:
        headers["x-amz-security-token"] = token
    names = sorted(headers)
    canonical = "\n".join(
        ["GET", "/", query, "".join(f"{n}:{headers[n]}\n" for n in names), ";".join(names),
         hashlib.sha256(b"").hexdigest()])
    scope = f"{datestamp}/{region}/sts/aws4_request"
    to_sign = "\n".join(["AWS4-HMAC-SHA256", amzdate, scope, hashlib.sha256(canonical.encode()).hexdigest()])
    key = sign(sign(sign(sign(("AWS4" + secret).encode(), datestamp), region), "sts"), "aws4_request")
    signature = hmac.new(key, to_sign.encode(), hashlib.sha256).hexdigest()
    auth = (f"AWS4-HMAC-SHA256 Credential={access}/{scope}, SignedHeaders={';'.join(names)}, "
            f"Signature={signature}")

    request = urllib.request.Request(f"https://{host}/?{query}", headers={
        "x-amz-date": amzdate, "Authorization": auth, **({"x-amz-security-token": token} if token else {})})
    try:
        with urllib.request.urlopen(request, timeout=20) as response:
            body = response.read().decode()
    except urllib.error.HTTPError as error:
        body = error.read().decode()
        code = re.search(r"<Code>([^<]+)</Code>", body)
        message = re.search(r"<Message>([^<]+)</Message>", body)
        print(f"{code.group(1) if code else error.code}: {message.group(1) if message else ''}")
        return 1
    except (urllib.error.URLError, TimeoutError) as error:
        print(f"could not reach {host}: {error}", file=sys.stderr)
        return 2
    arn = re.search(r"<Arn>([^<]+)</Arn>", body)
    print(arn.group(1) if arn else "accepted")
    return 0


sys.exit(main())
