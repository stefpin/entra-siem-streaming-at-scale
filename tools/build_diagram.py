"""Architecture diagram of the reference environment (draw.io, Azure icons from the built-in img/lib/azure2 library).
Run: python tools/build_diagram.py  ->  diagrams/architecture.drawio. Export with the draw.io desktop app, for example:
  draw.io --export --format png --scale 2 --border 12 --output docs/images/architecture.png diagrams/architecture.drawio
"""
import html
import os

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "..", "diagrams", "architecture.drawio")

BLUE, GOLD, NAVY, INK, MUTED, AMBER = "#0078D4", "#FFB900", "#243A5E", "#1F2A37", "#4A5A6E", "#8A5D00"
FONT = "fontFamily=Segoe UI;"
W, H = 1400, 710

cells = []
_next = [10]


def nid():
    _next[0] += 1
    return f"c{_next[0]}"


def esc(text):
    return "&lt;br&gt;".join(html.escape(p, quote=True) for p in text.split("\n"))


def vertex(value, x, y, w, h, style, parent="1"):
    cid = nid()
    cells.append(f'<mxCell id="{cid}" value="{esc(value)}" style="{style}" vertex="1" parent="{parent}">'
                 f'<mxGeometry x="{x}" y="{y}" width="{w}" height="{h}" as="geometry"/></mxCell>')
    return cid


def zone(title, x, y, w, h, fill="#F2F6FB", stroke=BLUE, dashed=False, size=17, parent="1", align="left"):
    style = (f"rounded=1;whiteSpace=wrap;html=1;arcSize=2;fillColor={fill};strokeColor={stroke};strokeWidth=1.5;"
             f"verticalAlign=top;align={align};spacingLeft=10;spacingRight=10;spacingTop=3;fontStyle=1;fontSize={size};fontColor={stroke};"
             f"{'dashed=1;dashPattern=6 4;' if dashed else ''}{FONT}container=1;collapsible=0;")
    return vertex(title, x, y, w, h, style, parent)


def icon(path, label, x, y, size=56, parent="1", right=False, fs=14):
    pos = ("labelPosition=right;verticalLabelPosition=middle;align=left;verticalAlign=middle;spacingLeft=6;" if right
           else "verticalLabelPosition=bottom;verticalAlign=top;spacingTop=2;")
    style = (f"image;html=1;image={path};{pos}labelBackgroundColor=none;aspect=fixed;imageAspect=0;"
             f"fontSize={fs};fontColor={INK};{FONT}")
    return vertex(label, x, y, size, size, style, parent)


def note(text, x, y, w, h, color=INK, size=14, bold=False, align="left", parent="1"):
    style = (f"text;html=1;whiteSpace=wrap;align={align};verticalAlign=top;fontSize={size};fontColor={color};"
             f"{'fontStyle=1;' if bold else ''}{FONT}spacing=0;")
    return vertex(text, x, y, w, h, style, parent)


def badge(text, x, y):
    style = (f"ellipse;whiteSpace=wrap;html=1;fillColor={GOLD};strokeColor={NAVY};strokeWidth=1.5;fontStyle=1;"
             f"fontSize=16;fontColor={NAVY};{FONT}")
    return vertex(text, x, y, 30, 30, style)


def tag(text, x, y, w=128, h=26, parent="1"):
    style = (f"rounded=1;whiteSpace=wrap;html=1;arcSize=45;fillColor={NAVY};strokeColor=none;fontStyle=1;"
             f"fontSize=14;fontColor=#FFFFFF;{FONT}")
    return vertex(text, x, y, w, h, style, parent)


def edge(src, dst, dashed=False, color=BLUE, width=2.5, exit_=None, entry=None, points=None):
    cid = nid()
    style = (f"edgeStyle=orthogonalEdgeStyle;rounded=1;html=1;strokeColor={color};strokeWidth={width};endArrow=block;"
             f"endFill=1;endSize=7;{'dashed=1;dashPattern=7 5;' if dashed else ''}")
    if exit_:
        style += f"exitX={exit_[0]};exitY={exit_[1]};exitDx=0;exitDy=0;"
    if entry:
        style += f"entryX={entry[0]};entryY={entry[1]};entryDx=0;entryDy=0;"
    pts = ""
    if points:
        pts = '<Array as="points">' + "".join(f'<mxPoint x="{px}" y="{py}"/>' for px, py in points) + "</Array>"
    cells.append(f'<mxCell id="{cid}" value="" style="{style}" edge="1" parent="1" source="{src}" target="{dst}">'
                 f'<mxGeometry relative="1" as="geometry">{pts}</mxGeometry></mxCell>')
    return cid


I = {
    "users": "img/lib/azure2/identity/Users.svg",
    "entra": "img/lib/azure2/other/Entra_Identity.svg",
    "diag": "img/lib/azure2/management_governance/Diagnostics_Settings.svg",
    "eh": "img/lib/azure2/analytics/Event_Hubs.svg",
    "adx": "img/lib/azure2/databases/Azure_Data_Explorer_Clusters.svg",
    "aca_env": "img/lib/azure2/other/Container_App_Environments.svg",
    "worker": "img/lib/azure2/other/Worker_Container_App.svg",
    "app": "img/lib/azure2/app_services/App_Services.svg",
    "monitor": "img/lib/azure2/management_governance/Monitor.svg",
    "law": "img/lib/azure2/analytics/Log_Analytics_Workspaces.svg",
    "nat": "img/lib/azure2/networking/NAT.svg",
    "pe": "img/lib/azure2/networking/Private_Endpoint.svg",
    "vm": "img/lib/azure2/compute/Virtual_Machine.svg",
    "bastion": "img/lib/azure2/networking/Bastions.svg",
}

TOP = 40  # room above the zones for the production edge

# ------------------------------------------------------------------ A: Entra tenant  (abs x 8-218, y 30-692)
zA = zone("Microsoft Entra ID", 8, TOP, 210, 662)
users = icon(I["users"], "People and a\ncanary sign in", 22, 52, size=48, parent=zA, right=True)
entra = icon(I["entra"], "Microsoft Entra ID\nall 25 log categories", 77, 196, parent=zA)               # abs 85-141, 226-282
tag("T0  event time", 41, 312, parent=zA)                                                              # abs 49-177, 342
diag = icon(I["diag"], "Diagnostic setting\nstreams every record", 77, 430, parent=zA)                  # abs 85-141, 460-516

# ------------------------------------------------------------------ B: Azure region (abs x 236-1078, y 30-692)
zB = zone("Azure  ·  managed identities, no keys", 236, TOP, 842, 662, align="right")

zEH = zone("Azure Event Hubs", 22, 44, 288, 380, fill="#FFFFFF", size=16, parent=zB)                  # abs 258-546, 74-454
eh = icon(I["eh"], "Event Hubs Standard\n32 TU · 32 partitions · 7 days\nconsumer groups adx · xsiam", 114, 40,
          size=60, parent=zEH)                                                                          # abs 372-432, 114-174
tag("T1  enqueued", 80, 182, parent=zEH)                                                               # abs 338-466, 256-282
zP = zone("Test only", 12, 226, 264, 142, fill="#FFF8E5", stroke=AMBER, dashed=True, size=14, parent=zEH)  # abs 270-534, 300-442
prem = icon(I["eh"], "Event Hubs Premium\n4 PU side by side · 1–4 PU growth", 106, 22, size=50, parent=zP)  # abs 376-426, 322-372

zX = zone("Azure Data Explorer", 324, 44, 262, 380, fill="#FFFFFF", size=16, parent=zB)              # abs 560-822, 74-454
adx = icon(I["adx"], "Stand-in for the SIEM\nreads consumer group adx\n2 to 32 nodes", 101, 40,
           size=60, parent=zX)                                                                          # abs 661-721, 114-174
tag("T2  searchable", 67, 182, parent=zX)                                                             # abs 627-755, 256-282
note("Real logs: streaming ingestion\nSynthetic: 10-second batches", 16, 300, 236, 50, color=MUTED, size=13,
     align="center", parent=zX)

zM = zone("Monitoring", 600, 44, 226, 380, fill="#FFFFFF", size=16, parent=zB)                       # abs 836-1062, 74-454
mon = icon(I["monitor"], "Azure Monitor\nthroughput · throttling\nCPU · memory", 85, 40, parent=zM)
law = icon(I["law"], "Log Analytics\nEvent Hubs error logs", 85, 218, parent=zM)

zN = zone("Virtual network", 22, 440, 804, 206, fill="#FFFFFF", size=16, parent=zB)  # abs 258-1062, 470-676
env = icon(I["aca_env"], "Container Apps\nenvironment", 34, 46, size=52, parent=zN)                   # abs 292
gen = icon(I["worker"], "Load generators\nreference day + bursts\n≈ 460 GB/day", 196, 46, size=52, parent=zN)  # abs 454-506, 516-568
canary = icon(I["worker"], "Canary\none real sign-in\na minute", 370, 46, size=52, parent=zN)         # abs 628-680
cc = icon(I["app"], "Demo Control\nCenter\nlive results", 538, 46, size=52, parent=zN)               # abs 796-848, 516-568
nat = icon(I["nat"], "NAT gateway\nfixed outbound IP", 706, 46, size=52, parent=zN)                  # abs 964-1016

# ------------------------------------------------------------------ C: production (abs x 1094-1392, y 30-372)
zC = zone("Production", 1094, TOP, 298, 342, fill="#FFFFFF", stroke=NAVY, dashed=True)
xs = vertex("Your SIEM\ne.g. Cortex XSIAM, Splunk,\nQRadar, Microsoft Sentinel\nits own consumer group", 22, 44, 254, 118,
            f"rounded=1;whiteSpace=wrap;html=1;arcSize=8;fillColor=#FFF3CC;strokeColor={GOLD};strokeWidth=2.5;"
            f"fontSize=15;fontColor={NAVY};fontStyle=1;{FONT}", parent=zC)                             # abs 1116-1370, 74-192
note("Not part of the test. Azure Data Explorer plays this role through the same hub and the same "
     "consumer-group model.", 18, 182, 262, 120, color=INK, size=14, parent=zC)

# ------------------------------------------------------------------ D: viewing (abs x 1094-1392, y 388-692)
zD = zone("Viewing only (optional)", 1094, 388, 298, 304, fill="#F2F6FB", size=16)
bastion = icon(I["bastion"], "Bastion", 34, 54, size=46, parent=zD)
vm = icon(I["vm"], "Viewing VM", 196, 54, size=46, parent=zD)
pe = icon(I["pe"], "Private endpoint\nto the hub (read-only)", 126, 176, size=46, parent=zD)

# ------------------------------------------------------------------ edges (solid = tested path; dashed = test-only or production)
edge(users, entra, exit_=(0.5, 1), entry=(0.3, 0), points=[(54, 206)])
edge(diag, eh, width=3.5, exit_=(1, 0.5), entry=(0, 0.3), points=[(227, 498), (227, 142)])
edge(gen, eh, exit_=(0.5, 0), entry=(0, 0.75), points=[(480, 472), (248, 472), (248, 169)])
edge(eh, adx, width=3.5, exit_=(1, 0.3), entry=(0, 0.3))
edge(prem, adx, dashed=True, color=AMBER, width=2, exit_=(1, 0.5), entry=(0, 0.8), points=[(600, 357), (600, 172)])
edge(adx, cc, color=MUTED, width=2, exit_=(1, 0.75), entry=(0.5, 0), points=[(829, 169), (829, 480)])
edge(eh, xs, dashed=True, color=NAVY, width=2.5, exit_=(0.85, 0), entry=(0, 0.5), points=[(423, 28), (1086, 28), (1086, 143)])
edge(bastion, vm, color=MUTED, width=1.5, exit_=(1, 0.5), entry=(0, 0.5))

# edge labels
note("consumer\ngroup adx", 448, 88, 92, 36, color=BLUE, size=13, bold=True, align="center")
note("own database per test", 604, 310, 150, 20, color=AMBER, size=13, bold=True)
note("production: the SIEM reads its own consumer group", 560, 0, 380, 18, color=NAVY, size=14, bold=True, align="center")

# numbered steps
badge("1", 74, 146)
badge("2", 212, 310)
badge("3", 233, 380)
badge("4", 520, 138)
badge("5", 814, 340)
badge("6", 980, 13)

xml = ('<mxfile host="drawio" type="device"><diagram id="entra-siem-demo" name="Reference environment">'
       f'<mxGraphModel dx="{W}" dy="{H}" grid="0" gridSize="10" guides="1" tooltips="1" connect="1" arrows="1" fold="1" '
       f'page="1" pageScale="1" pageWidth="{W}" pageHeight="{H}" background="#FFFFFF" math="0" shadow="0"><root>'
       '<mxCell id="0"/><mxCell id="1" parent="0"/>' + "".join(cells) + '</root></mxGraphModel></diagram></mxfile>')
with open(OUT, "w", encoding="utf-8") as fh:
    fh.write(xml)
print("written", OUT, len(cells), "cells")
