"""Synthetic Microsoft Entra log generator for the Entra-to-SIEM streaming demo (Python standard library only).

Builds records in the Azure Monitor diagnostic format that Microsoft Entra ID sends to Event Hubs
({"records": [...]}) and posts them to the event hub over HTTPS with a managed identity. Every event
carries Azure Data Explorer routing properties (Table, Format, IngestionMappingReference), so the
stand-in keeps synthetic data apart from the real Entra logs. Every 10 seconds each replica also sends
a ledger event with what it sent, so completeness can be proven.

Synthetic data is clearly marked: a fixed fake tenant ID, user names in the reserved domain
contoso.example, IP addresses from the documentation ranges (RFC 5737) and record IDs of the form
GGGGGGGG-5ee0-4d00-8000-SSSSSSSSSSSS (generator ID + 12-digit sequence number).

Environment variables (set by main.bicep and by the Demo Control Center's load modes):
  EH_NAMESPACE      <namespace>.servicebus.windows.net
  EH_NAME           event hub name (entra-logs)
  AZURE_CLIENT_ID   client ID of the generator's user-assigned managed identity
  DAILY_GB          decimal GB per day for all replicas together (0 = idle)
  SHAPE             profile | flat | diurnal (profile replays PROFILE; diurnal is a simple built-in curve)
  PROFILE           comma-separated values of the reference day in local time, evenly spaced from 00:00 (any count,
                    for example 96 values per 15 minutes); only the shape is used
  BURST_EVERY_MIN   0 = no bursts; otherwise pause every N minutes and then catch up (Entra catching up after a
  BURST_OFFSET_MIN    late export batch): pause starts at OFFSET minutes past each period,
  BURST_PAUSE_SEC     lasts PAUSE seconds,
  BURST_FACTOR        then the generator sends FACTOR times the normal rate until the pause is made up
  REPLICAS          number of replicas sharing the load
  LOAD_MODE         label written to the ledger (light, real, real-peak ...)
  THREADS           sender threads per replica (default 4)
  MESSAGE_BYTES     bytes of records per Event Hubs event (default 240000; the reference tenant's events average 73 KB)
  BATCH_EVENTS      events per HTTPS request (default 0 = as many as fit in REQUEST_BYTES)
  REQUEST_BYTES     target size of one HTTPS request (default 900000; Event Hubs accepts up to 1 MB)
  MIX               log-type weights, for example "SignInLogs:7,AuditLogs:3" (default: MIX_DEFAULT below)
  TZ_OFFSET_HOURS   local time offset for the curves (7 = Jakarta)
  TEMPLATES_GZ_B64  optional gzip+base64 templates.json made by make_templates.py
  DRY_RUN           1 = build messages locally, validate them and print sizes; nothing is sent
"""
import base64
import gzip
import http.client
import itertools
import json
import os
import random
import re
import sys
import threading
import time
import urllib.parse
import urllib.request
import uuid
from datetime import datetime, timedelta, timezone

EH_NAMESPACE = os.environ.get("EH_NAMESPACE", "")
EH_NAME = os.environ.get("EH_NAME", "entra-logs")
CLIENT_ID = os.environ.get("AZURE_CLIENT_ID", "")
DAILY_GB = float(os.environ.get("DAILY_GB", "18") or 0)
SHAPE = os.environ.get("SHAPE", "diurnal")
REPLICAS = max(1, int(os.environ.get("REPLICAS", "1") or 1))
LOAD_MODE = os.environ.get("LOAD_MODE", "light")
THREADS = max(1, int(os.environ.get("THREADS", "4") or 4))
TZ_OFFSET = int(os.environ.get("TZ_OFFSET_HOURS", "7") or 7)
MESSAGE_BYTES = int(os.environ.get("MESSAGE_BYTES", "240000") or 240000)   # records per event
REQUEST_BYTES = int(os.environ.get("REQUEST_BYTES", "900000") or 900000)
# JSON-escaping the event bodies inside the request adds about 10%; keep each request under REQUEST_BYTES.
BATCH_EVENTS = int(os.environ.get("BATCH_EVENTS", "0") or 0) or max(1, int(REQUEST_BYTES / (MESSAGE_BYTES * 1.12)))
MAX_REQUEST = 1000000
BURST_EVERY = float(os.environ.get("BURST_EVERY_MIN", "0") or 0) * 60
BURST_OFFSET = float(os.environ.get("BURST_OFFSET_MIN", "0") or 0) * 60
BURST_PAUSE = float(os.environ.get("BURST_PAUSE_SEC", "180") or 180)
BURST_FACTOR = max(1.1, float(os.environ.get("BURST_FACTOR", "2.0") or 2.0))
LEDGER_SECONDS = 10
DRY_RUN = os.environ.get("DRY_RUN", "") == "1"

FAKE_TENANT = "00000000-5ee0-4d00-8000-0000000000a1"
DOMAIN = "contoso.example"
GEN_ID = uuid.uuid4().hex[:8]
SEQ = itertools.count(1)
ROUTE_SYNTH = {"Table": "SynthRaw", "Format": "multijson", "IngestionMappingReference": "SynthRawMap"}
ROUTE_LEDGER = {"Table": "GeneratorLedger", "Format": "multijson", "IngestionMappingReference": "LedgerMap"}

# Hourly load shape in local time: quiet nights, morning peak 08:00-09:00. Normalised so
# the daily average is exactly 1.0; the peak is then about 3x the average. Used when SHAPE=diurnal.
DIURNAL = [0.35, 0.30, 0.30, 0.30, 0.35, 0.50, 0.90, 1.80, 3.00, 2.80, 2.00, 1.50,
           1.20, 1.40, 1.30, 1.20, 1.10, 0.90, 0.70, 0.55, 0.45, 0.40, 0.40, 0.35]
_MEAN = sum(DIURNAL) / 24.0
DIURNAL = [x / _MEAN for x in DIURNAL]


def load_profile(text):
    """PROFILE: the reference day as evenly spaced values from 00:00 local time, normalised to an average of 1.0."""
    values = [float(v) for v in text.replace(";", ",").split(",") if v.strip()]
    if len(values) < 2 or sum(values) <= 0:
        return DIURNAL
    mean = sum(values) / len(values)
    return [v / mean for v in values]


PROFILE = load_profile(os.environ.get("PROFILE", ""))


def shape_factor(now_utc):
    if SHAPE not in ("diurnal", "profile"):
        return 1.0
    curve = PROFILE if SHAPE == "profile" else DIURNAL
    local = now_utc + timedelta(hours=TZ_OFFSET)
    pos = (local.hour * 3600 + local.minute * 60 + local.second) / 86400.0 * len(curve)
    i = int(pos) % len(curve)
    frac = pos - int(pos)
    return curve[i] + (curve[(i + 1) % len(curve)] - curve[i]) * frac


def target_bytes_per_second(now_utc):
    return DAILY_GB * 1e9 / 86400.0 / REPLICAS * shape_factor(now_utc)


def in_pause(now_utc):
    """True during the pause of a burst. The schedule follows the clock, so every replica pauses together."""
    if BURST_EVERY <= 0:
        return False
    t = (now_utc.timestamp() - BURST_OFFSET) % BURST_EVERY
    return t < BURST_PAUSE


def utc_stamp(dt=None):
    dt = dt or datetime.now(timezone.utc)
    return dt.strftime("%Y-%m-%dT%H:%M:%S.%f") + "0Z"


# ------------------------------------------------------------------ managed identity token
class TokenProvider:
    def __init__(self, resource):
        self.resource = resource
        self.lock = threading.Lock()
        self.token = None
        self.expires = 0

    def get(self, force=False):
        with self.lock:
            if force or not self.token or time.time() > self.expires - 600:
                query = {"resource": self.resource, "api-version": "2019-08-01"}
                if CLIENT_ID:
                    query["client_id"] = CLIENT_ID
                req = urllib.request.Request(os.environ["IDENTITY_ENDPOINT"] + "?" + urllib.parse.urlencode(query),
                                             headers={"X-IDENTITY-HEADER": os.environ["IDENTITY_HEADER"]})
                with urllib.request.urlopen(req, timeout=30) as resp:
                    data = json.loads(resp.read())
                self.token = data["access_token"]
                self.expires = int(float(data.get("expires_on", time.time() + 3600)))
            return self.token


# ------------------------------------------------------------------ synthetic population
FIRST = ["Adi", "Budi", "Citra", "Dewi", "Eko", "Fajar", "Gita", "Hendra", "Indah", "Joko", "Kartika", "Lestari",
         "Made", "Nur", "Putri", "Rizky", "Sari", "Taufik", "Wulan", "Yusuf", "Agus", "Rina", "Dian", "Bayu"]
LAST = ["Santoso", "Wijaya", "Pratama", "Saputra", "Hidayat", "Kusuma", "Nugroho", "Siregar", "Lubis", "Harahap",
        "Sitompul", "Wibowo", "Setiawan", "Gunawan", "Halim", "Tanjung", "Simanjuntak", "Purnomo", "Rahman", "Yulianto"]
USERS = 40000
APPS = [("00000002-0000-0ff1-ce00-000000000000", "Office 365 Exchange Online"),
        ("1fec8e78-bce4-4aaf-ab1b-5451cc387264", "Microsoft Teams"),
        ("4765445b-32c6-49b0-83e6-1d93765276ca", "OfficeHome"),
        ("c44b4083-3bb0-49c1-b47d-974e53cbdf3c", "Azure Portal"),
        ("29d9ed98-a469-4536-ade2-f981bc1d605e", "Microsoft Authentication Broker"),
        ("2793995e-0a7d-40d7-bd35-6968ba142197", "My Apps"),
        ("5ee0a001-0000-4000-8000-000000000001", "Line-of-Business Portal (demo)"),
        ("5ee0a001-0000-4000-8000-000000000002", "Order Management (demo)"),
        ("5ee0a001-0000-4000-8000-000000000003", "Sales Dashboard (demo)")]
SERVICE_PRINCIPALS = [("5ee0b001-0000-4000-8000-%012d" % i, n) for i, n in enumerate(
    ["svc-orders-batch", "svc-ml-scoring", "svc-invoice-export", "svc-anomaly-model", "svc-crm-sync",
     "svc-report-exporter", "svc-hr-sync", "svc-api-gateway"], start=1)]
MANAGED_IDENTITIES = [("5ee0c001-0000-4000-8000-%012d" % i, n) for i, n in enumerate(
    ["mi-aks-prod-01", "mi-func-reports", "mi-logicapp-onboarding", "mi-adf-dwh", "mi-vm-batch-01"], start=1)]
IPS = ["%s.%d" % (net, h) for net in ("192.0.2", "198.51.100", "203.0.113") for h in range(1, 255)]
CITIES = [("Jakarta", "DKI Jakarta", -6.2088, 106.8456), ("Surabaya", "Jawa Timur", -7.2575, 112.7521),
          ("Bandung", "Jawa Barat", -6.9175, 107.6191), ("Medan", "Sumatera Utara", 3.5952, 98.6722),
          ("Makassar", "Sulawesi Selatan", -5.1477, 119.4327), ("Denpasar", "Bali", -8.6705, 115.2126),
          ("Semarang", "Jawa Tengah", -6.9667, 110.4167), ("Yogyakarta", "DI Yogyakarta", -7.7956, 110.3695)]
AGENTS = ["Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/142.0.0.0 Safari/537.36 Edg/142.0.0.0",
          "Mozilla/5.0 (iPhone; CPU iPhone OS 18_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.6 Mobile/15E148 Safari/604.1",
          "Mozilla/5.0 (Linux; Android 15; SM-S928B) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/142.0.0.0 Mobile Safari/537.36",
          "Microsoft Office/16.0 (Windows NT 10.0; Microsoft Outlook 16.0.19127; Pro)"]
DEVICES = [("Windows 11", "Edge 142.0.0"), ("iOS 18.6", "Mobile Safari 18.6"), ("Android 15", "Chrome Mobile 142"),
           ("Windows 11", "Chrome 142.0.0")]
CA_POLICIES = ["Require MFA for all users", "Block legacy authentication", "Require compliant device for admins",
               "Block high-risk sign-ins", "Require MFA for Azure management", "Session timeout 8h on unmanaged devices",
               "Block access from untrusted countries", "Require app protection policy on mobile",
               "Password change on high user risk", "Require MFA for guests", "Block unknown device platforms",
               "Require terms of use for contractors"]
SIGNIN_RESULTS = [(0, "", 0.91), (50126, "Error validating credentials due to invalid username or password.", 0.05),
                  (50074, "Strong Authentication is required.", 0.03), (53003, "Access has been blocked by Conditional Access policies.", 0.01)]
NI_RESULTS = [(0, "", 0.97), (50173, "The provided grant has expired due to it being revoked.", 0.02),
              (70044, "The session has expired or is invalid due to sign-in frequency checks by conditional access.", 0.01)]
SP_RESULTS = [(0, "", 0.98), (7000215, "Invalid client secret provided.", 0.02)]
AUDIT_ACTIVITIES = [("Update user", "UserManagement", "Update", "User"),
                    ("Add member to group", "GroupManagement", "Assign", "Group"),
                    ("Reset user password", "UserManagement", "Update", "User"),
                    ("Update conditional access policy", "Policy", "Update", "Policy"),
                    ("Add app role assignment to service principal", "ApplicationManagement", "Assign", "ServicePrincipal")]
# Microsoft first-party services that sign in to each other (MicrosoftServicePrincipalSignInLogs); public app IDs.
MICROSOFT_SERVICES = [("00000002-0000-0ff1-ce00-000000000000", "Office 365 Exchange Online"),
                      ("00000003-0000-0ff1-ce00-000000000000", "Office 365 SharePoint Online"),
                      ("cc15fd57-2c6c-4117-a88c-83b1d56b4bbe", "Microsoft Teams Services"),
                      ("fc780465-2017-40d4-a0c5-307022471b92", "WindowsDefenderATP"),
                      ("c5393580-f805-4401-95e8-94b7a6ef2fc2", "Office 365 Management APIs"),
                      ("797f4846-ba00-4fd7-ba43-dac1f8f63013", "Windows Azure Service Management API")]
MS_RESOURCES = [("00000003-0000-0000-c000-000000000000", "Microsoft Graph"),
                ("797f4846-ba00-4fd7-ba43-dac1f8f63013", "Azure Resource Manager"),
                ("cfa8b339-82a2-471a-a3c9-0fc0be7a4093", "Azure Key Vault")]
GRAPH_CALLS = [("GET", "v1.0", "https://graph.microsoft.com/v1.0/me/messages?$top=25&$select=subject,from,receivedDateTime", 200, 0.30),
               ("GET", "v1.0", "https://graph.microsoft.com/v1.0/users/@@UID@@/memberOf?$select=id,displayName", 200, 0.20),
               ("GET", "v1.0", "https://graph.microsoft.com/v1.0/me/calendarView?startDateTime=2026-11-25T00:00:00Z&endDateTime=2026-11-26T00:00:00Z", 200, 0.15),
               ("POST", "v1.0", "https://graph.microsoft.com/v1.0/$batch", 200, 0.10),
               ("GET", "beta", "https://graph.microsoft.com/beta/deviceManagement/managedDevices?$top=100", 200, 0.10),
               ("GET", "v1.0", "https://graph.microsoft.com/v1.0/groups?$filter=startswith(displayName,'GRP-')&$top=50", 200, 0.10),
               ("PATCH", "v1.0", "https://graph.microsoft.com/v1.0/users/@@UID@@", 204, 0.03),
               ("GET", "v1.0", "https://graph.microsoft.com/v1.0/users/@@UID@@/photo/$value", 404, 0.02)]
AADGRAPH_CALLS = [("GET", "https://graph.windows.net/@@TENANT@@/users/@@UID@@/memberOf?api-version=1.6-internal", 200, 0.6),
                  ("GET", "https://graph.windows.net/@@TENANT@@/tenantDetails?api-version=1.6", 200, 0.4)]
GRAPH_SCOPES = ["Mail.Read User.Read Calendars.Read", "User.Read.All GroupMember.Read.All", "Directory.Read.All",
                "DeviceManagementManagedDevices.Read.All", ""]


def pick_weighted(items):
    r = random.random()
    acc = 0.0
    for it in items:
        acc += it[-1]
        if r <= acc:
            return it
    return items[0]


# ------------------------------------------------------------------ record templates
def _ca_policies(n):
    out = []
    for i in range(n):
        out.append({"id": "5ee0d001-0000-4000-8000-%012d" % (i + 1), "displayName": CA_POLICIES[i % len(CA_POLICIES)],
                    "enforcedGrantControls": ["Mfa"] if i % 3 == 0 else [],
                    "enforcedSessionControls": ["SignInFrequency"] if i % 4 == 1 else [],
                    "result": "success" if i % 3 == 0 else "notApplied",
                    "conditionsSatisfied": 3 if i % 3 == 0 else 0, "conditionsNotSatisfied": 0 if i % 3 == 0 else 4,
                    "includeRulesSatisfied": [{"conditionalAccessCondition": "application", "ruleSatisfied": "allApps"},
                                              {"conditionalAccessCondition": "users", "ruleSatisfied": "allUsers"}] if i % 3 == 0 else [],
                    "excludeRulesSatisfied": [], "sessionControlsNotSatisfied": []})
    return out


def _signin_template(category, interactive, ca_count):
    props = {
        "id": "@@ID@@", "createdDateTime": "@@TIME@@", "userDisplayName": "@@NAME@@", "userPrincipalName": "@@UPN@@",
        "userId": "@@UID@@", "appId": "@@APPID@@", "appDisplayName": "@@APPNAME@@", "ipAddress": "@@IP@@",
        "ipAddressFromResourceProvider": "", "status": {"errorCode": "@@ERRNUM@@", "failureReason": "@@REASON@@",
                                                           "additionalDetails": "@@REASON@@"},
        "clientAppUsed": "Browser" if interactive else "Mobile Apps and Desktop clients", "userAgent": "@@AGENT@@",
        "deviceDetail": {"deviceId": "@@DEVID@@", "displayName": "@@DEVNAME@@", "operatingSystem": "@@OS@@",
                         "browser": "@@BROWSER@@", "isCompliant": True, "isManaged": True, "trustType": "Azure AD joined"},
        "location": {"city": "@@CITY@@", "state": "@@STATE@@", "countryOrRegion": "ID",
                     "geoCoordinates": {"latitude": "@@LAT@@", "longitude": "@@LON@@"}},
        "mfaDetail": {"authMethod": "Mobile app notification", "authDetail": None} if interactive else {},
        "correlationId": "@@CORR@@", "conditionalAccessStatus": "success",
        "appliedConditionalAccessPolicies": _ca_policies(ca_count), "authenticationContextClassReferences": [],
        "originalRequestId": "@@REQ@@", "isInteractive": interactive, "tokenIssuerName": "", "tokenIssuerType": "AzureAD",
        "authenticationProcessingDetails": [{"key": "Legacy TLS (TLS 1.0, 1.1, 3DES)", "value": "False"},
                                            {"key": "Is CAE Token", "value": "True"},
                                            {"key": "Oauth Scope Info", "value": "[\"openid\",\"profile\",\"email\",\"offline_access\"]"}],
        "networkLocationDetails": [], "processingTimeInMilliseconds": 112, "riskDetail": "none", "riskLevelAggregated": "none",
        "riskLevelDuringSignIn": "none", "riskState": "none", "riskEventTypes": [], "riskEventTypes_v2": [],
        "resourceDisplayName": "Microsoft Graph", "resourceId": "00000003-0000-0000-c000-000000000000",
        "resourceTenantId": "@@TENANT@@", "homeTenantId": "@@TENANT@@", "authenticationMethodsUsed": [],
        "authenticationDetails": [{"authenticationStepDateTime": "@@TIME@@", "authenticationMethod": "Password",
                                   "authenticationMethodDetail": "Password in the cloud", "succeeded": True,
                                   "authenticationStepResultDetail": "Correct password", "authenticationStepRequirement": "Primary authentication",
                                   "StatusSequence": 0, "RequestSequence": 0},
                                  {"authenticationStepDateTime": "@@TIME@@", "authenticationMethod": "Mobile app notification",
                                   "authenticationMethodDetail": "", "succeeded": True,
                                   "authenticationStepResultDetail": "MFA successfully completed",
                                   "authenticationStepRequirement": "Multifactor authentication",
                                   "StatusSequence": 0, "RequestSequence": 1}] if interactive else [],
        "authenticationRequirementPolicies": [{"requirementProvider": "multiConditionalAccess", "detail": "Conditional Access"}],
        "sessionLifetimePolicies": [], "authenticationRequirement": "multiFactorAuthentication" if interactive else "singleFactorAuthentication",
        "servicePrincipalId": "", "userType": "Member", "flaggedForReview": False, "isTenantRestricted": False,
        "autonomousSystemNumber": 64496, "crossTenantAccessType": "none", "privateLinkDetails": {}, "ssoExtensionVersion": "",
        "uniqueTokenIdentifier": "@@UTI@@", "incomingTokenType": "none" if interactive else "refreshToken",
        "authenticationProtocol": "none", "originalTransferMethod": "none", "clientCredentialType": "none",
        "managedServiceIdentity": {"msiType": "none", "associatedResourceId": "", "federatedTokenId": "", "federatedTokenIssuer": ""},
        "sessionId": "@@SESSION@@", "signInIdentifier": "@@UPN@@", "signInIdentifierType": "userPrincipalName",
        "appOwnerTenantId": "f8cdef31-a31e-4b4a-93e4-5f571e91255a", "resourceOwnerTenantId": "f8cdef31-a31e-4b4a-93e4-5f571e91255a",
        "rngcStatus": 0, "signInTokenProtectionStatus": "none",
        "tokenProtectionStatusDetails": {"signInSessionStatus": "unbound", "signInSessionStatusCode": 1002}}
    return {"time": "@@TIME@@", "resourceId": "/tenants/@@TENANT@@/providers/Microsoft.aadiam", "operationName": "Sign-in activity",
            "operationVersion": "1.0", "category": category, "tenantId": "@@TENANT@@", "resultType": "@@RESULTSTR@@",
            "resultSignature": "None", "resultDescription": "@@REASON@@", "durationMs": 0, "callerIpAddress": "@@IP@@",
            "correlationId": "@@CORR@@", "identity": "@@NAME@@", "Level": 4, "location": "ID", "properties": props}


def _workload_template(category, msi):
    props = {
        "id": "@@ID@@", "createdDateTime": "@@TIME@@", "appId": "@@APPID@@", "appDisplayName": "@@APPNAME@@",
        "servicePrincipalId": "@@UID@@", "servicePrincipalName": "@@APPNAME@@", "ipAddress": "@@IP@@",
        "status": {"errorCode": "@@ERRNUM@@", "failureReason": "@@REASON@@"},
        "location": {"city": "@@CITY@@", "state": "@@STATE@@", "countryOrRegion": "ID",
                     "geoCoordinates": {"latitude": "@@LAT@@", "longitude": "@@LON@@"}},
        "correlationId": "@@CORR@@", "conditionalAccessStatus": "notApplied", "appliedConditionalAccessPolicies": [],
        "resourceDisplayName": "Azure Key Vault" if msi else "Microsoft Graph",
        "resourceId": "cfa8b339-82a2-471a-a3c9-0fc0be7a4093" if msi else "00000003-0000-0000-c000-000000000000",
        "servicePrincipalCredentialKeyId": "", "servicePrincipalCredentialThumbprint": "",
        "clientCredentialType": "managedIdentity" if msi else "clientAssertion", "federatedCredentialId": "",
        "uniqueTokenIdentifier": "@@UTI@@", "tokenIssuerType": "AzureAD", "isInteractive": False,
        "authenticationProcessingDetails": [{"key": "Azure AD App Authentication Library", "value": "Family: MSAL Library: MSAL.Python 1.31"}],
        "managedServiceIdentity": {"msiType": "userAssigned" if msi else "none",
                                   "associatedResourceId": "/subscriptions/5ee0e001-0000-4000-8000-000000000001/resourceGroups/rg-demo/providers/Microsoft.Web/sites/@@APPNAME@@" if msi else "",
                                   "federatedTokenId": "", "federatedTokenIssuer": ""}}
    return {"time": "@@TIME@@", "resourceId": "/tenants/@@TENANT@@/providers/Microsoft.aadiam", "operationName": "Sign-in activity",
            "operationVersion": "1.0", "category": category, "tenantId": "@@TENANT@@", "resultType": "@@RESULTSTR@@",
            "resultSignature": "None", "resultDescription": "@@REASON@@", "durationMs": 0, "callerIpAddress": "@@IP@@",
            "correlationId": "@@CORR@@", "identity": "@@APPNAME@@", "Level": 4, "location": "ID", "properties": props}


def _audit_template():
    props = {
        "id": "@@ID@@", "category": "@@AUDITCAT@@", "correlationId": "@@CORR@@", "result": "success", "resultReason": "",
        "activityDisplayName": "@@ACTIVITY@@", "activityDateTime": "@@TIME@@", "loggedByService": "Core Directory",
        "operationType": "@@OPTYPE@@",
        "initiatedBy": {"user": {"id": "@@UID@@", "displayName": None, "userPrincipalName": "@@UPN@@", "ipAddress": "@@IP@@",
                                 "roles": []}},
        "targetResources": [{"id": "@@TARGETID@@", "displayName": None, "type": "@@TARGETTYPE@@", "userPrincipalName": "@@TARGETUPN@@",
                             "modifiedProperties": [{"displayName": "AccountEnabled", "oldValue": "[true]", "newValue": "[true]"},
                                                    {"displayName": "Department", "oldValue": "[\"Sales\"]",
                                                     "newValue": "[\"Operations\"]"},
                                                    {"displayName": "JobTitle", "oldValue": "[\"Analyst\"]",
                                                     "newValue": "[\"Senior Analyst\"]"},
                                                    {"displayName": "Included Updated Properties", "oldValue": None,
                                                     "newValue": "\"AccountEnabled, Department, JobTitle\""}],
                             "administrativeUnits": []}],
        "additionalDetails": [{"key": "UserType", "value": "Member"}, {"key": "User-Agent", "value": "@@AGENT@@"},
                              {"key": "TargetId.UserType", "value": "Member"}]}
    return {"time": "@@TIME@@", "resourceId": "/tenants/@@TENANT@@/providers/Microsoft.aadiam", "operationName": "@@ACTIVITY@@",
            "operationVersion": "1.0", "category": "AuditLogs", "tenantId": "@@TENANT@@", "resultSignature": "None",
            "durationMs": 0, "callerIpAddress": "@@IP@@", "correlationId": "@@CORR@@", "Level": 4, "properties": props}


def _ms_service_template():
    """MicrosoftServicePrincipalSignInLogs: Microsoft's own services signing in to each other (field list of a real record)."""
    props = {
        "id": "@@ID@@", "createdDateTime": "@@TIME@@", "userDisplayName": "", "userPrincipalName": "", "userId": "",
        "agent": {"agentType": "notAgentic", "agentSubjectType": "notAgentic"}, "appId": "@@APPID@@",
        "appDisplayName": "@@APPNAME@@", "ipAddress": "@@IP@@", "ipAddressFromResourceProvider": "",
        "status": {"errorCode": "@@ERRNUM@@"}, "clientAppUsed": "Unknown", "userAgent": "",
        "deviceDetail": {"deviceId": "", "operatingSystem": "Linux", "browser": "Microsoft Identity", "isCompliant": False,
                         "isManaged": False, "trustType": ""},
        "location": {"city": "", "state": "", "countryOrRegion": "", "geoCoordinates": {"latitude": 0, "longitude": 0}},
        "correlationId": "@@CORR@@", "conditionalAccessStatus": "notApplied", "appliedConditionalAccessPolicies": [],
        "authenticationContextClassReferences": [], "originalRequestId": "@@REQ@@", "isInteractive": False,
        "tokenIssuerName": "", "tokenIssuerType": "AzureAD",
        "authenticationProcessingDetails": [{"key": "Azure AD App Authentication Library", "value": "Family: MSAL Library: MSAL.NET 4.66"}],
        "clientCredentialType": "clientAssertion", "processingTimeInMilliseconds": 21, "riskDetail": "none",
        "riskLevelAggregated": "none", "riskLevelDuringSignIn": "none", "riskState": "none", "riskEventTypes": [],
        "riskEventTypes_v2": [], "resourceDisplayName": "@@RESNAME@@", "resourceId": "@@RESID@@", "resourceTenantId": "@@TENANT@@",
        "homeTenantId": "", "tenantId": "@@TENANT@@", "homeTenantName": "", "authenticationDetails": [],
        "authenticationRequirementPolicies": [], "sessionLifetimePolicies": [], "authenticationRequirement": "",
        "alternateSignInName": "", "signInIdentifier": "", "servicePrincipalName": "@@APPNAME@@",
        "signInEventTypes": ["servicePrincipal"], "servicePrincipalId": "@@UID@@", "federatedCredentialId": "",
        "userType": "Member", "flaggedForReview": False, "isTenantRestricted": False, "crossTenantAccessType": "none",
        "privateLinkDetails": {}, "servicePrincipalCredentialKeyId": "", "servicePrincipalCredentialThumbprint": "",
        "uniqueTokenIdentifier": "@@UTI@@", "incomingTokenType": "none", "authenticationProtocol": "none",
        "appServicePrincipalId": None, "resourceServicePrincipalId": "@@SPID@@", "signInTokenProtectionStatus": "none",
        "tokenProtectionStatusDetails": {"signInSessionStatus": "none", "signInSessionStatusCode": 0},
        "originalTransferMethod": "none", "isThroughGlobalSecureAccess": False, "globalSecureAccessIpAddress": "",
        "conditionalAccessAudiences": ["@@RESID@@"], "sessionId": "", "clientSessionId": "", "rootActorId": "",
        "appOwnerTenantId": "f8cdef31-a31e-4b4a-93e4-5f571e91255a", "resourceOwnerTenantId": "f8cdef31-a31e-4b4a-93e4-5f571e91255a",
        "sourceAppClientId": "", "redirectUrl": ""}
    return {"time": "@@TIME@@", "resourceId": "/tenants/@@TENANT@@/providers/Microsoft.aadiam", "operationName": "Sign-in activity",
            "operationVersion": "1.0", "category": "MicrosoftServicePrincipalSignInLogs", "tenantId": "@@TENANT@@",
            "resultType": "@@RESULTSTR@@", "resultSignature": "SUCCESS", "durationMs": 0, "callerIpAddress": "@@IP@@",
            "correlationId": "@@CORR@@", "level": "4", "properties": props}


def _graph_template():
    """MicrosoftGraphActivityLogs: one HTTP request to Microsoft Graph (field list of a real record).
    requestId carries the synthetic record ID so completeness can be counted."""
    props = {
        "__UDI_RequiredFields_TenantId": "@@TENANT@@", "__UDI_RequiredFields_UniqueId": "@@REQ@@",
        "__UDI_RequiredFields_EventTime": "@@TICKS@@", "__UDI_RequiredFields_RegionScope": "AS",
        "timeGenerated": "@@TIME@@", "location": "Southeast Asia", "requestId": "@@ID@@", "operationId": "@@REQ@@",
        "clientRequestId": "@@CORR@@", "apiVersion": "@@APIVER@@", "requestMethod": "@@METHOD@@",
        "responseStatusCode": "@@HTTPSTATUS@@", "tenantId": "@@TENANT@@", "durationMs": "@@DURMS@@",
        "responseSizeBytes": "@@SIZE@@", "signInActivityId": "@@UTI@@", "roles": "", "appId": "@@APPID@@",
        "UserPrincipalObjectID": "@@UID@@", "scopes": "@@SCOPES@@", "identityProvider": "https://sts.windows.net/@@TENANT@@/",
        "clientAuthMethod": "0", "wids": "b79fbf4d-3ef9-4689-8143-76b194e85509", "isReplay": False, "C_Idtyp": "user",
        "C_Iat": "@@EPOCH@@", "ipAddress": "@@IP@@", "userAgent": "@@AGENT@@", "requestUri": "@@URI@@",
        "atContentP": "", "atContentH": "", "C_Sid": "@@SESSION@@", "C_DeviceId": "@@DEVID@@", "policyEvaluated": False,
        "conditionalAccessStatus": "", "servicePrincipalId": "@@SPID@@", "tokenIssuedAt": "@@TIME@@"}
    return {"time": "@@TIME@@", "resourceId": "/tenants/@@TENANT@@/providers/Microsoft.aadiam",
            "operationName": "Microsoft Graph Activity", "operationVersion": "@@APIVER@@",
            "category": "MicrosoftGraphActivityLogs", "resultSignature": "@@HTTPSTATUSSTR@@", "durationMs": "@@DURUS@@",
            "callerIpAddress": "@@IP@@", "correlationId": "@@CORR@@", "level": "Informational", "location": "Southeast Asia",
            "properties": props, "tenantId": "@@TENANT@@"}


def _aadgraph_template():
    """AzureADGraphActivityLogs: one request to the legacy Azure AD Graph API (field list of a real record)."""
    props = {
        "__UDI_RequiredFields_TenantId": "@@TENANT@@", "__UDI_RequiredFields_UniqueId": "@@REQ@@",
        "__UDI_RequiredFields_EventTime": "@@TICKS@@", "__UDI_RequiredFields_RegionScope": "AS",
        "timeGenerated": "@@TIME@@", "location": "SoutheastAsia", "env_cloud_role": "RestDirectoryService",
        "directAccessSource": "Unknown", "requestId": "@@ID@@", "httpMethod": "@@METHOD@@", "httpStatusCode": "@@HTTPSTATUS@@",
        "tenantId": "@@TENANT@@", "durationMs": "@@DURMS@@", "responseSizeBytes": "@@SIZE@@", "signInActivityId": "@@UTI@@",
        "roles": "", "apiVersion": "1.6-internal", "appId": "@@APPID@@", "scopes": "", "identityProvider": "https://sts.windows.net/@@TENANT@@/",
        "clientAuthMethod": 2, "wids": "", "issuedAt": "@@TIME@@", "callerIpAddress": "@@IP@@", "userAgent": "@@AGENT@@",
        "requestUri": "@@URI@@", "sessionId": "", "deviceId": "", "actorType": "Application", "userId": "",
        "servicePrincipalId": "@@SPID@@", "isReplay": False}
    return {"time": "@@TIME@@", "operationName": "AAD Graph Activity", "category": "AzureADGraphActivityLogs",
            "location": "SoutheastAsia", "properties": props, "tenantId": "@@TENANT@@"}


NUMERIC_TOKENS = ("@@ERRNUM@@", "@@LAT@@", "@@LON@@", "@@HTTPSTATUS@@", "@@DURMS@@", "@@SIZE@@", "@@TICKS@@")
TOKEN_RE = re.compile(r"(@@[A-Z0-9_]+@@)")


def compile_template(text):
    for tok in NUMERIC_TOKENS:
        text = text.replace('"%s"' % tok, tok)
    parts = TOKEN_RE.split(text)
    slots = [(i, p) for i, p in enumerate(parts) if TOKEN_RE.fullmatch(p)]
    return parts, slots


def builtin_templates():
    raw = {"SignInLogs": _signin_template("SignInLogs", True, 18),
           "NonInteractiveUserSignInLogs": _signin_template("NonInteractiveUserSignInLogs", False, 16),
           "ServicePrincipalSignInLogs": _workload_template("ServicePrincipalSignInLogs", False),
           "ManagedIdentitySignInLogs": _workload_template("ManagedIdentitySignInLogs", True),
           "AuditLogs": _audit_template(),
           "MicrosoftServicePrincipalSignInLogs": _ms_service_template(),
           "MicrosoftGraphActivityLogs": _graph_template(),
           "AzureADGraphActivityLogs": _aadgraph_template()}
    return {k: json.dumps(v, separators=(",", ":")) for k, v in raw.items()}


def load_templates():
    templates = builtin_templates()
    blob = os.environ.get("TEMPLATES_GZ_B64", "")
    if blob:
        custom = json.loads(gzip.decompress(base64.b64decode(blob)).decode("utf-8"))
        templates.update({k: v for k, v in custom.items() if k in templates})
        print("templates: custom for", sorted(custom), flush=True)
    return {k: compile_template(v) for k, v in templates.items()}


# Share of records per log type (an assumption: adjust it to your tenant's volume per log type). Sign-ins of
# users and services plus Microsoft Graph activity carry almost all the volume.
MIX_DEFAULT = ("NonInteractiveUserSignInLogs:35,MicrosoftGraphActivityLogs:20,MicrosoftServicePrincipalSignInLogs:15,"
               "ManagedIdentitySignInLogs:10,ServicePrincipalSignInLogs:8,SignInLogs:7,AuditLogs:3,AzureADGraphActivityLogs:2")


def parse_mix(text):
    pairs = []
    for item in text.split(","):
        if ":" in item:
            name, weight = item.split(":", 1)
            if name.strip() in TEMPLATE_NAMES and float(weight) > 0:
                pairs.append((name.strip(), float(weight)))
            else:
                print("MIX: ignoring %r" % item, flush=True)
    total = sum(w for _, w in pairs) or 1.0
    return [(n, w / total) for n, w in pairs]


TEMPLATE_NAMES = set(builtin_templates())
MIX = parse_mix(os.environ.get("MIX", "") or MIX_DEFAULT) or parse_mix(MIX_DEFAULT)


class RecordFactory:
    def __init__(self):
        self.templates = load_templates()
        self.user_ids = {}

    def _user(self):
        n = random.randint(1, USERS)
        upn = "user%05d@%s" % (n, DOMAIN)
        uid = self.user_ids.get(n)
        if uid is None:
            uid = str(uuid.uuid5(uuid.NAMESPACE_DNS, upn))
            self.user_ids[n] = uid
        name = "%s %s" % (FIRST[n % len(FIRST)], LAST[(n // len(FIRST)) % len(LAST)])
        return upn, uid, name

    def make(self, now):
        category = pick_weighted(MIX)[0]
        parts, slots = self.templates[category]
        seq = next(SEQ)
        city = random.choice(CITIES)
        upn, uid, name = self._user()
        values = {"@@ID@@": "%s-5ee0-4d00-8000-%012d" % (GEN_ID, seq), "@@TIME@@": now, "@@TENANT@@": FAKE_TENANT,
                  "@@CORR@@": str(uuid.uuid4()), "@@REQ@@": str(uuid.uuid4()), "@@SESSION@@": str(uuid.uuid4()),
                  "@@UTI@@": base64.urlsafe_b64encode(os.urandom(16)).decode()[:22], "@@IP@@": random.choice(IPS),
                  "@@CITY@@": city[0], "@@STATE@@": city[1], "@@LAT@@": "%.4f" % city[2], "@@LON@@": "%.4f" % city[3],
                  "@@AGENT@@": random.choice(AGENTS)}
        if category in ("SignInLogs", "NonInteractiveUserSignInLogs"):
            err = pick_weighted(SIGNIN_RESULTS if category == "SignInLogs" else NI_RESULTS)
            app = random.choice(APPS)
            dev = random.choice(DEVICES)
            values.update({"@@UPN@@": upn, "@@UID@@": uid, "@@NAME@@": name, "@@APPID@@": app[0], "@@APPNAME@@": app[1],
                           "@@ERRNUM@@": str(err[0]), "@@RESULTSTR@@": str(err[0]), "@@REASON@@": err[1] or "Success",
                           "@@DEVID@@": str(uuid.uuid5(uuid.NAMESPACE_OID, upn)), "@@DEVNAME@@": "ESD-LT-%05d" % (hash(upn) % 99999),
                           "@@OS@@": dev[0], "@@BROWSER@@": dev[1]})
        elif category in ("ServicePrincipalSignInLogs", "ManagedIdentitySignInLogs"):
            wl = random.choice(MANAGED_IDENTITIES if category == "ManagedIdentitySignInLogs" else SERVICE_PRINCIPALS)
            err = pick_weighted(SP_RESULTS)
            values.update({"@@APPID@@": wl[0], "@@APPNAME@@": wl[1], "@@UID@@": wl[0], "@@ERRNUM@@": str(err[0]),
                           "@@RESULTSTR@@": str(err[0]), "@@REASON@@": err[1] or "Success", "@@NAME@@": wl[1], "@@UPN@@": ""})
        elif category == "MicrosoftServicePrincipalSignInLogs":
            svc, res = random.choice(MICROSOFT_SERVICES), random.choice(MS_RESOURCES)
            values.update({"@@APPID@@": svc[0], "@@APPNAME@@": svc[1], "@@UID@@": str(uuid.uuid5(uuid.NAMESPACE_OID, svc[0])),
                           "@@SPID@@": str(uuid.uuid5(uuid.NAMESPACE_OID, res[0])), "@@RESID@@": res[0], "@@RESNAME@@": res[1],
                           "@@ERRNUM@@": "0", "@@RESULTSTR@@": "0", "@@REASON@@": "Success", "@@NAME@@": svc[1], "@@UPN@@": ""})
        elif category in ("MicrosoftGraphActivityLogs", "AzureADGraphActivityLogs"):
            graph = category == "MicrosoftGraphActivityLogs"
            call = pick_weighted(GRAPH_CALLS if graph else AADGRAPH_CALLS)
            method, api, uri, status = (call[0], call[1], call[2], call[3]) if graph else (call[0], "1.6-internal", call[1], call[2])
            app = random.choice(APPS)
            ts = datetime.now(timezone.utc)
            values.update({"@@UPN@@": upn, "@@UID@@": uid, "@@NAME@@": name, "@@APPID@@": app[0], "@@APPNAME@@": app[1],
                           "@@SPID@@": str(uuid.uuid5(uuid.NAMESPACE_OID, app[0])), "@@METHOD@@": method, "@@APIVER@@": api,
                           "@@URI@@": uri.replace("@@UID@@", uid).replace("@@TENANT@@", FAKE_TENANT),
                           "@@HTTPSTATUS@@": str(status), "@@HTTPSTATUSSTR@@": str(status),
                           "@@DURMS@@": str(random.randint(20, 900)), "@@DURUS@@": str(random.randint(20000, 900000)),
                           "@@SIZE@@": str(random.randint(300, 60000) if status == 200 else 0),
                           "@@TICKS@@": str(int(ts.timestamp() * 1e7) + 621355968000000000),
                           "@@EPOCH@@": str(int(ts.timestamp()) - random.randint(60, 3500)),
                           "@@SCOPES@@": random.choice(GRAPH_SCOPES),
                           "@@DEVID@@": str(uuid.uuid5(uuid.NAMESPACE_OID, upn)),
                           "@@ERRNUM@@": "0", "@@RESULTSTR@@": str(status), "@@REASON@@": ""})
        else:
            act = random.choice(AUDIT_ACTIVITIES)
            t_upn, t_uid, _ = self._user()
            values.update({"@@UPN@@": upn, "@@UID@@": uid, "@@NAME@@": name, "@@ACTIVITY@@": act[0], "@@AUDITCAT@@": act[1],
                           "@@OPTYPE@@": act[2], "@@TARGETTYPE@@": act[3], "@@TARGETID@@": t_uid, "@@TARGETUPN@@": t_upn,
                           "@@ERRNUM@@": "0", "@@RESULTSTR@@": "0", "@@REASON@@": ""})
        out = list(parts)
        for i, tok in slots:
            out[i] = values.get(tok, "")
        return "".join(out)


# ------------------------------------------------------------------ rate limiter and counters
class Bucket:
    """Token bucket at the mode's rate. During a burst pause it lets nothing through and records the bytes that were
    not sent; afterwards it runs at BURST_FACTOR times the rate until they are made up, so the daily volume stays
    the same. phases_seen tells the ledger which phases a 10-second window contained."""

    def __init__(self):
        self.lock = threading.Lock()
        self.tokens = 0.0
        self.last = time.time()
        self.owed = 0.0
        self.phase = "normal"
        self.phases_seen = set()

    def _rate(self, now_dt, dt):
        base = target_bytes_per_second(now_dt)
        if in_pause(now_dt):
            self.owed += base * dt
            return 0.0, "pause"
        if self.owed > 0:
            self.owed = max(0.0, self.owed - base * (BURST_FACTOR - 1.0) * dt)
            return base * BURST_FACTOR, "catch-up"
        return base, "normal"

    def take_phases(self):
        with self.lock:
            seen, self.phases_seen = self.phases_seen or {self.phase}, set()
            return "+".join(sorted(seen))

    def acquire(self, n):
        while True:
            with self.lock:
                now = time.time()
                rate, self.phase = self._rate(datetime.fromtimestamp(now, timezone.utc), now - self.last)
                self.phases_seen.add(self.phase)
                if rate <= 0:
                    self.tokens, self.last = 0.0, now
                    wait = 1.0 if self.phase == "pause" else 5.0
                else:
                    self.tokens = min(rate * 2.0 + n, self.tokens + (now - self.last) * rate)
                    self.last = now
                    if self.tokens >= n:
                        self.tokens -= n
                        return
                    wait = min(5.0, (n - self.tokens) / rate)
            time.sleep(wait)


class Counters:
    FIELDS = ("Records", "Bytes", "Events", "Requests", "Retries", "Errors")

    def __init__(self):
        self.lock = threading.Lock()
        self.window = dict.fromkeys(self.FIELDS, 0)
        self.total = dict.fromkeys(self.FIELDS, 0)

    def add(self, **kw):
        with self.lock:
            for k, v in kw.items():
                self.window[k] += v
                self.total[k] += v

    def take_window(self):
        with self.lock:
            snap, self.window = self.window, dict.fromkeys(self.FIELDS, 0)
            return snap


# ------------------------------------------------------------------ sending
class Sender:
    PATH = "/%s/messages?timeout=60&api-version=2014-01"
    # Event Hubs (and the NAT gateway) close idle HTTPS connections, so the first request after a burst pause or a quiet
    # spell used to fail with an EOF and count as a retry. Reconnect before sending when the connection sat idle this long.
    IDLE_RECONNECT_SECONDS = float(os.environ.get("IDLE_RECONNECT_SEC", "30") or 30)

    def __init__(self, tokens, counters):
        self.tokens = tokens
        self.counters = counters
        self.conn = None
        self.last_used = 0.0

    def _close(self):
        try:
            if self.conn is not None:
                self.conn.close()
        except Exception:
            pass
        self.conn = None

    def _connection(self):
        if self.conn is not None and time.monotonic() - self.last_used > self.IDLE_RECONNECT_SECONDS:
            self._close()
        if self.conn is None:
            self.conn = http.client.HTTPSConnection(EH_NAMESPACE, 443, timeout=60)
        return self.conn

    def post(self, items, count_retries=True):
        """items: list of (body_str, properties). Retries until accepted, except for client errors (400-404).
        A request that would exceed Event Hubs' 1 MB limit is split in two."""
        payload = json.dumps([{"Body": b, "UserProperties": p} for b, p in items]).encode("utf-8")
        if len(payload) > MAX_REQUEST and len(items) > 1:
            half = len(items) // 2
            return self.post(items[:half], count_retries) and self.post(items[half:], count_retries)
        delay, force = 0.5, False
        while True:
            try:
                conn = self._connection()
                conn.request("POST", self.PATH % EH_NAME, body=payload,
                             headers={"Authorization": "Bearer " + self.tokens.get(force),
                                      "Content-Type": "application/vnd.microsoft.servicebus.json"})
                resp = conn.getresponse()
                text = resp.read()
                self.last_used = time.monotonic()
                if resp.status in (200, 201):
                    return True
                if resp.status == 401:
                    force = True
                elif resp.status in (400, 404, 413):
                    print("client error %d: %s" % (resp.status, text[:300]), flush=True)
                    if count_retries:
                        self.counters.add(Errors=1)
                    return False
                elif resp.status == 403:
                    print("403 forbidden (role assignment not active yet?) - retrying in 30 s", flush=True)
                    delay = 30.0
            except Exception as exc:  # network errors: reconnect and retry
                print("send error: %s" % exc, flush=True)
                self._close()
            if count_retries:
                self.counters.add(Retries=1)
            time.sleep(delay)
            delay = min(delay * 2, 15.0)


def build_event(factory, target_bytes):
    now = utc_stamp()
    records, size = [], 0
    while size < target_bytes:
        rec = factory.make(now)
        records.append(rec)
        size += len(rec)
    return '{"records":[' + ",".join(records) + "]}", len(records), size


def sender_loop(tokens, counters, bucket):
    factory = RecordFactory()
    sender = Sender(tokens, counters)
    want = MESSAGE_BYTES * BATCH_EVENTS
    while True:
        bucket.acquire(want)
        items, n_rec, n_bytes = [], 0, 0
        for _ in range(BATCH_EVENTS):
            body, n, s = build_event(factory, MESSAGE_BYTES)
            items.append((body, ROUTE_SYNTH))
            n_rec += n
            n_bytes += s
        if sender.post(items):
            counters.add(Records=n_rec, Bytes=n_bytes, Events=len(items), Requests=1)


def ledger_loop(tokens, counters, bucket):
    sender = Sender(tokens, counters)
    start = datetime.now(timezone.utc)
    while True:
        time.sleep(LEDGER_SECONDS)
        end = datetime.now(timezone.utc)
        snap = counters.take_window()
        entry = {"GeneratorId": GEN_ID, "WindowStart": utc_stamp(start), "WindowEnd": utc_stamp(end), "Mode": LOAD_MODE,
                 "TargetMBps": round(target_bytes_per_second(end) / 1e6, 4), "Phase": bucket.take_phases()}
        entry.update(snap)
        sender.post([(json.dumps(entry), ROUTE_LEDGER)], count_retries=False)
        start = end


def stats_loop(counters, bucket):
    last = dict(counters.total)
    while True:
        time.sleep(60)
        cur = dict(counters.total)
        mb = (cur["Bytes"] - last["Bytes"]) / 1e6
        print("%s gen=%s mode=%s phase=%s achieved=%.3f MB/s target=%.3f MB/s records/s=%.1f retries=%d errors=%d" % (
            utc_stamp(), GEN_ID, LOAD_MODE, bucket.phase, mb / 60, target_bytes_per_second(datetime.now(timezone.utc)) / 1e6,
            (cur["Records"] - last["Records"]) / 60, cur["Retries"] - last["Retries"], cur["Errors"] - last["Errors"]),
            flush=True)
        last = cur


def dry_run():
    factory = RecordFactory()
    sizes = {}
    for _ in range(8000):
        rec = factory.make(utc_stamp())
        obj = json.loads(rec)
        sizes.setdefault(obj["category"], []).append(len(rec))
    total = sum(sum(v) for v in sizes.values())
    print("records: 8000, average %.0f bytes" % (total / 8000))
    for cat, vals in sorted(sizes.items(), key=lambda kv: -len(kv[1])):
        print("  %-36s %5d records (%4.1f%%), average %6.0f bytes, %4.1f%% of bytes" % (
            cat, len(vals), 100.0 * len(vals) / 8000, sum(vals) / len(vals), 100.0 * sum(vals) / total))
    body, n, s = build_event(factory, MESSAGE_BYTES)
    json.loads(body)
    req = json.dumps([{"Body": body, "UserProperties": ROUTE_SYNTH}] * BATCH_EVENTS)
    print("one event: %d records, %d bytes of records; one request: %d events = %d bytes (limit %d)" % (
        n, s, BATCH_EVENTS, len(req), MAX_REQUEST))
    curve = PROFILE if SHAPE == "profile" else DIURNAL
    peak = max(curve)
    avg_mbps = DAILY_GB * 1e9 / 86400 / 1e6
    print("shape %s: %d points per day, peak factor %.2f at %s local time, lowest %.2f" % (
        SHAPE, len(curve), peak, "%02d:%02d" % divmod(int(curve.index(peak) * 1440 / len(curve)), 60), min(curve)))
    print("DAILY_GB %.0f: average %.2f MB/s, busiest %.2f MB/s, catch-up at the busiest time %.2f MB/s" % (
        DAILY_GB, avg_mbps, avg_mbps * (peak if SHAPE in ("profile", "diurnal") else 1.0),
        avg_mbps * (peak if SHAPE in ("profile", "diurnal") else 1.0) * (BURST_FACTOR if BURST_EVERY > 0 else 1.0)))
    if BURST_EVERY > 0:
        # simulate one burst period at a constant rate to show the pause and the catch-up
        b, sent, normal, t0 = Bucket(), 0.0, 0.0, datetime(2026, 11, 25, 2, 0, tzinfo=timezone.utc)
        phases = []
        for sec in range(int(BURST_EVERY)):
            now = t0 + timedelta(seconds=sec)
            rate, phase = b._rate(now, 1.0)
            sent += rate
            normal += target_bytes_per_second(now)
            phases.append(phase)
        print("burst every %.0f min at +%.0f min: pause %d s, catch-up %d s at %.1fx; one period sends %.4f of the normal volume" % (
            BURST_EVERY / 60, BURST_OFFSET / 60, phases.count("pause"), phases.count("catch-up"), BURST_FACTOR,
            sent / normal))


def main():
    if DRY_RUN:
        dry_run()
        return
    if not EH_NAMESPACE:
        sys.exit("EH_NAMESPACE is not set")
    print("generator %s starting: mode=%s daily_gb=%s shape=%s replicas=%d threads=%d event=%d bytes x %d per request "
          "burst=%s hub=%s/%s mix=%s" % (
              GEN_ID, LOAD_MODE, DAILY_GB, SHAPE, REPLICAS, THREADS, MESSAGE_BYTES, BATCH_EVENTS,
              "every %.0f min, %.0f s pause, %.1fx" % (BURST_EVERY / 60, BURST_PAUSE, BURST_FACTOR) if BURST_EVERY else "off",
              EH_NAMESPACE, EH_NAME, ",".join("%s:%.0f%%" % (n, w * 100) for n, w in MIX)), flush=True)
    tokens = TokenProvider("https://eventhubs.azure.net")
    tokens.get()
    counters = Counters()
    bucket = Bucket()
    for _ in range(THREADS):
        threading.Thread(target=sender_loop, args=(tokens, counters, bucket), daemon=True).start()
    threading.Thread(target=ledger_loop, args=(tokens, counters, bucket), daemon=True).start()
    stats_loop(counters, bucket)


if __name__ == "__main__" or __name__ == "builtins":
    main()
