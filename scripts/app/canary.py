"""Latency canary for the Entra-to-SIEM streaming demo (Python standard library only).

Runs once a minute as a Container Apps job. It makes one real Microsoft Entra service-principal sign-in
without any secret:
  1. gets a token for audience api://AzureADTokenExchange from its user-assigned managed identity, then
  2. uses that token as a client assertion for the app registration "esd-latency-canary", which trusts the
     managed identity through a federated identity credential (client credentials flow).
Entra writes each sign-in to ServicePrincipalSignInLogs, which flows to Event Hubs and Azure Data Explorer
like every other Entra log. The dashboard compares the sign-in time with the time it became searchable.

Environment variables (set by main.bicep): TENANT_ID, CANARY_APP_ID, MI_CLIENT_ID
"""
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone

TENANT = os.environ["TENANT_ID"]
APP_ID = os.environ["CANARY_APP_ID"]
MI_CLIENT_ID = os.environ["MI_CLIENT_ID"]


def managed_identity_assertion():
    query = urllib.parse.urlencode({"resource": "api://AzureADTokenExchange", "api-version": "2019-08-01",
                                    "client_id": MI_CLIENT_ID})
    req = urllib.request.Request(os.environ["IDENTITY_ENDPOINT"] + "?" + query,
                                 headers={"X-IDENTITY-HEADER": os.environ["IDENTITY_HEADER"]})
    with urllib.request.urlopen(req, timeout=20) as resp:
        return json.loads(resp.read())["access_token"]


def sign_in(assertion):
    form = urllib.parse.urlencode({
        "client_id": APP_ID,
        "scope": "https://graph.microsoft.com/.default",
        "grant_type": "client_credentials",
        "client_assertion_type": "urn:ietf:params:oauth:client-assertion-type:jwt-bearer",
        "client_assertion": assertion}).encode("ascii")
    req = urllib.request.Request("https://login.microsoftonline.com/%s/oauth2/v2.0/token" % TENANT, data=form,
                                 headers={"Content-Type": "application/x-www-form-urlencoded"})
    try:
        with urllib.request.urlopen(req, timeout=20) as resp:
            json.loads(resp.read())
            return resp.status, "token issued"
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read().decode("utf-8", "replace")[:400]


def main():
    started = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")
    status, detail = sign_in(managed_identity_assertion())
    print(json.dumps({"canarySignInUtc": started, "httpStatus": status, "result": detail}), flush=True)
    if status != 200:
        sys.exit(1)


if __name__ == "__main__" or __name__ == "builtins":
    main()
