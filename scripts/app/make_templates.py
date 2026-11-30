"""Turns real Entra records captured from Azure Data Explorer into generator templates.

Input:  a JSON file with one real record per log type, exported by ops\35-capture-templates.ps1
        (query E7 in queries.kql): [{"Category": "...", "Record": {...}}, ...]
Output: templates.json - {"<Category>": "<record JSON with @@TOKENS@@>"} for generator.py
        (pass it with: .\40-set-load.ps1 -Mode 1x -TemplatesFile <path>)

Every value that could identify a real person, tenant, device or address is replaced by a generator token,
and the real tenant ID and domain are replaced everywhere else as well. Review the output before use.

Usage: python make_templates.py captured.json templates.json <real-tenant-id> <real-domain>
"""
import json
import sys

SUPPORTED = {"SignInLogs", "NonInteractiveUserSignInLogs", "ServicePrincipalSignInLogs",
             "ManagedIdentitySignInLogs", "AuditLogs", "MicrosoftServicePrincipalSignInLogs",
             "MicrosoftGraphActivityLogs", "AzureADGraphActivityLogs"}
GRAPH = ("MicrosoftGraphActivityLogs", "AzureADGraphActivityLogs")


def put(obj, path, value):
    cur = obj
    for key in path[:-1]:
        if not isinstance(cur, dict) or key not in cur or cur[key] is None:
            return
        cur = cur[key]
    if isinstance(cur, dict) and path[-1] in cur:
        cur[path[-1]] = value


def tokenize(category, rec):
    rec = json.loads(json.dumps(rec))
    for path, tok in [(("time",), "@@TIME@@"), (("tenantId",), "@@TENANT@@"), (("correlationId",), "@@CORR@@"),
                      (("callerIpAddress",), "@@IP@@"), (("resultType",), "@@RESULTSTR@@"),
                      (("resultDescription",), "@@REASON@@"),
                      (("resourceId",), "/tenants/@@TENANT@@/providers/Microsoft.aadiam")]:
        put(rec, path, tok)
    p = rec.get("properties", {})
    common = [("id", "@@ID@@"), ("correlationId", "@@CORR@@"), ("ipAddress", "@@IP@@"), ("createdDateTime", "@@TIME@@"),
              ("activityDateTime", "@@TIME@@"), ("uniqueTokenIdentifier", "@@UTI@@"), ("originalRequestId", "@@REQ@@"),
              ("sessionId", "@@SESSION@@"), ("homeTenantId", "@@TENANT@@"), ("resourceTenantId", "@@TENANT@@"),
              ("userAgent", "@@AGENT@@")]
    for key, tok in common:
        if key in p:
            p[key] = tok
    if category in ("SignInLogs", "NonInteractiveUserSignInLogs"):
        for key, tok in [("userPrincipalName", "@@UPN@@"), ("userDisplayName", "@@NAME@@"), ("userId", "@@UID@@"),
                         ("signInIdentifier", "@@UPN@@"), ("appId", "@@APPID@@"), ("appDisplayName", "@@APPNAME@@")]:
            if key in p:
                p[key] = tok
        rec["identity"] = "@@NAME@@"
        put(p, ("deviceDetail", "deviceId"), "@@DEVID@@")
        put(p, ("deviceDetail", "displayName"), "@@DEVNAME@@")
        put(p, ("deviceDetail", "operatingSystem"), "@@OS@@")
        put(p, ("deviceDetail", "browser"), "@@BROWSER@@")
    elif category in ("ServicePrincipalSignInLogs", "ManagedIdentitySignInLogs", "MicrosoftServicePrincipalSignInLogs"):
        for key, tok in [("appId", "@@APPID@@"), ("appDisplayName", "@@APPNAME@@"), ("servicePrincipalName", "@@APPNAME@@"),
                         ("servicePrincipalId", "@@UID@@")]:
            if key in p:
                p[key] = tok
        if category == "MicrosoftServicePrincipalSignInLogs":
            for key, tok in [("resourceId", "@@RESID@@"), ("resourceDisplayName", "@@RESNAME@@"),
                             ("resourceServicePrincipalId", "@@SPID@@"), ("tenantId", "@@TENANT@@")]:
                if key in p:
                    p[key] = tok
            if isinstance(p.get("conditionalAccessAudiences"), list):
                p["conditionalAccessAudiences"] = ["@@RESID@@"]
        rec["identity"] = "@@APPNAME@@"
    elif category in GRAPH:
        # One HTTP request to Microsoft Graph or Azure AD Graph; requestId carries the synthetic record ID.
        for key, tok in [("requestId", "@@ID@@"), ("operationId", "@@REQ@@"), ("clientRequestId", "@@CORR@@"),
                         ("__UDI_RequiredFields_UniqueId", "@@REQ@@"), ("__UDI_RequiredFields_TenantId", "@@TENANT@@"),
                         ("__UDI_RequiredFields_EventTime", "@@TICKS@@"), ("timeGenerated", "@@TIME@@"),
                         ("tokenIssuedAt", "@@TIME@@"), ("issuedAt", "@@TIME@@"), ("appId", "@@APPID@@"),
                         ("UserPrincipalObjectID", "@@UID@@"), ("userId", "@@UID@@"), ("servicePrincipalId", "@@SPID@@"),
                         ("ipAddress", "@@IP@@"), ("callerIpAddress", "@@IP@@"), ("userAgent", "@@AGENT@@"),
                         ("requestUri", "@@URI@@"), ("signInActivityId", "@@UTI@@"), ("requestMethod", "@@METHOD@@"),
                         ("httpMethod", "@@METHOD@@"), ("responseStatusCode", "@@HTTPSTATUS@@"),
                         ("httpStatusCode", "@@HTTPSTATUS@@"), ("responseSizeBytes", "@@SIZE@@"), ("durationMs", "@@DURMS@@"),
                         ("tenantId", "@@TENANT@@"), ("C_Sid", "@@SESSION@@"), ("C_DeviceId", "@@DEVID@@"),
                         ("C_Iat", "@@EPOCH@@"), ("sessionId", ""), ("deviceId", "")]:
            if key in p and not (tok == "" and not p[key]):
                p[key] = tok
        if "durationMs" in rec:
            rec["durationMs"] = "@@DURUS@@"
        if "resultSignature" in rec:
            rec["resultSignature"] = "@@HTTPSTATUSSTR@@"
        if "operationVersion" in rec:
            rec["operationVersion"] = "@@APIVER@@"
        if "apiVersion" in p and category == "MicrosoftGraphActivityLogs":
            p["apiVersion"] = "@@APIVER@@"
    else:
        put(p, ("initiatedBy", "user", "userPrincipalName"), "@@UPN@@")
        put(p, ("initiatedBy", "user", "id"), "@@UID@@")
        put(p, ("initiatedBy", "user", "ipAddress"), "@@IP@@")
        put(p, ("initiatedBy", "user", "displayName"), None)
        put(p, ("initiatedBy", "app", "displayName"), "@@NAME@@")
        if p.get("targetResources"):
            p["targetResources"][0]["id"] = "@@TARGETID@@"
            if "userPrincipalName" in p["targetResources"][0]:
                p["targetResources"][0]["userPrincipalName"] = "@@TARGETUPN@@"
        p["activityDisplayName"] = "@@ACTIVITY@@"
        p["category"] = "@@AUDITCAT@@"
        p["operationType"] = "@@OPTYPE@@"
        rec["operationName"] = "@@ACTIVITY@@"
    put(p, ("status", "errorCode"), "@@ERRNUM@@")
    put(p, ("status", "failureReason"), "@@REASON@@")
    put(p, ("location", "city"), "@@CITY@@")
    put(p, ("location", "state"), "@@STATE@@")
    put(p, ("location", "countryOrRegion"), "ID")
    put(p, ("location", "geoCoordinates", "latitude"), "@@LAT@@")
    put(p, ("location", "geoCoordinates", "longitude"), "@@LON@@")
    if isinstance(p.get("authenticationDetails"), list):
        for step in p["authenticationDetails"]:
            if isinstance(step, dict) and "authenticationStepDateTime" in step:
                step["authenticationStepDateTime"] = "@@TIME@@"
    return rec


def main():
    if len(sys.argv) != 5:
        sys.exit(__doc__)
    src, dst, tenant_id, domain = sys.argv[1:]
    captured = json.load(open(src, encoding="utf-8-sig"))   # Windows PowerShell 5.1 writes UTF-8 with a BOM
    out = {}
    for row in captured:
        cat, rec = row.get("Category"), row.get("Record")
        if isinstance(rec, str):
            try:
                rec = json.loads(rec)
            except ValueError:
                rec = None
        if cat not in SUPPORTED or not isinstance(rec, dict):
            continue
        text = json.dumps(tokenize(cat, rec), separators=(",", ":"))
        text = text.replace(tenant_id, "@@TENANT@@").replace(domain, "contoso.example").replace(domain.lower(), "contoso.example")
        out[cat] = text
        print("%-30s %6d bytes" % (cat, len(text)))
    json.dump(out, open(dst, "w", encoding="utf-8"), indent=1)
    print("written:", dst, "| categories:", ", ".join(sorted(out)) or "none",
          "| missing (built-in templates stay):", ", ".join(sorted(SUPPORTED - set(out))) or "none")


if __name__ == "__main__":
    main()
