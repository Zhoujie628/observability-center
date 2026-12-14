#!/usr/bin/env python3
# Copyright (c) 2026 Huawei Technologies Co., Ltd.
# All Rights Reserved.
#
# SPDX-License-Identifier: Apache-2.0
#
#    Licensed under the Apache License, Version 2.0 (the License); you may
#    not use this file except in compliance with the License. You may obtain
#    a copy of the License at
#
#         http://www.apache.org/licenses/LICENSE-2.0
#
#    Unless required by applicable law or agreed to in writing, software
#    distributed under the License is distributed on an AS IS BASIS, WITHOUT
#    WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. See the
#    License for the specific language governing permissions and limitations
#    under the License.

"""Verify a success run from an OTel Collector detailed debug-exporter log."""
import argparse
import bisect
import collections
import json
import re
from pathlib import Path


def field(block, name):
    match = re.search(r"(?m)^\s*" + re.escape(name) + r"\s*:\s*(.*?)\s*$", block)
    return match.group(1) if match else ""


def string_attribute(block, name):
    match = re.search(r"(?m)^\s*-> " + re.escape(name) + r": Str\((.*?)\)\s*$", block)
    return match.group(1) if match else ""


def parse_links(block):
    marker = re.search(r"(?m)^\s*SpanLinks:\s*$", block)
    if not marker:
        return []
    links_text = block[marker.end():]
    links = []
    matches = list(re.finditer(r"(?m)^\s*SpanLink #\d+\s*$", links_text))
    for index, match in enumerate(matches):
        end = matches[index + 1].start() if index + 1 < len(matches) else len(links_text)
        part = links_text[match.end():end]
        link_trace = field(part, "Trace ID")
        link_span = field(part, "Span ID")
        if re.fullmatch(r"[0-9a-f]{32}", link_trace) and re.fullmatch(r"[0-9a-f]{16}", link_span):
            links.append((link_trace, link_span))
    return links


def verify(path, run_id, scenario="success", isolated=False):
    text = Path(path).read_text(encoding="utf-8-sig", errors="replace")
    services = [(m.start(), m.group(1)) for m in re.finditer(
        r"(?m)^\s*-> service\.name: Str\(([^)]+)\)\s*$", text)]
    service_offsets = [item[0] for item in services]
    records = list(re.finditer(r"(?m)^(?:Span|LogRecord) #\d+\s*$", text))
    spans, webhook_logs = [], []
    for index, match in enumerate(records):
        end = records[index + 1].start() if index + 1 < len(records) else len(text)
        block = text[match.end():end]
        if match.group().startswith("Span"):
            links_marker = re.search(r"(?m)^\s*SpanLinks:\s*$", block)
            head = block[:links_marker.start()] if links_marker else block
            item = {name: field(head, name) for name in ("Trace ID", "Parent ID", "ID", "Name", "Kind", "Status code")}
            item["eventKey"] = tuple(string_attribute(head, name) for name in (
                "gen_ai.agent.a2a.streaming-event", "gen_ai.agent.a2a.task_id",
                "gen_ai.agent.a2at.artifact.name", "gen_ai.agent.a2a.task.status.state"))
            item["links"] = parse_links(block)
            service_index = bisect.bisect_right(service_offsets, match.start()) - 1
            item["service"] = services[service_index][1] if service_index >= 0 else ""
            if re.fullmatch(r"[0-9a-f]{32}", item["Trace ID"]) and re.fullmatch(r"[0-9a-f]{16}", item["ID"]):
                spans.append(item)
        elif field(block, "EventName") == "demo.webhook.received":
            run = re.search(r"(?m)^\s*-> run_id: Str\((.*?)\)\s*$", block)
            if run and run.group(1) == run_id:
                webhook_logs.append((field(block, "Trace ID"), field(block, "Span ID"),
                                     string_attribute(block, "demo.webhook.trace_context")))

    if len(webhook_logs) != 1:
        raise ValueError(f"expected one received webhook log for run, found {len(webhook_logs)}")
    trace_id, push_id, trace_association = webhook_logs[0]
    if trace_association != "matched":
        raise ValueError("webhook did not receive a matching sender trace context")
    trace = [span for span in spans if span["Trace ID"] == trace_id]
    by_id = {span["ID"]: span for span in trace}
    if len(by_id) != len(trace):
        raise ValueError("duplicate span IDs in trace")
    stream_entries = {(span["ID"], span["Kind"], span["service"])
                      for span in trace if span["Name"] == "SendStreamingMessage"}
    linked_stream_spans = [
        span for span in spans
        if span["Trace ID"] != trace_id
        and span["Name"] in ("SendStreamingMessage-event", "SendStreamingMessage-end")
        and any((link_trace == trace_id and (link_span, span["Kind"], span["service"]) in stream_entries)
                for link_trace, link_span in span["links"])
    ]
    if isolated:
        allowed = {(span["Trace ID"], span["ID"]) for span in trace} | {(span["Trace ID"], span["ID"]) for span in linked_stream_spans}
        if any((span["Trace ID"], span["ID"]) not in allowed for span in spans):
            raise ValueError("isolated run contains spans in other traces")
    expected_services = {"complaint-waimo", "complaint-transport", "complaint-west", "complaint-east"}
    if not expected_services.issubset({span["service"] for span in trace}):
        raise ValueError("not all four demo services appear in the trace")
    error_count = sum(span["Status code"] == "Error" for span in trace)
    if scenario == "success" and error_count:
        raise ValueError("success run contains error spans")
    if scenario != "success" and not error_count:
        raise ValueError("failure run did not record an error span")
    push = by_id.get(push_id)
    if not push or (push["Name"], push["Kind"], push["service"]) != ("SendPushNotification", "Client", "complaint-transport"):
        raise ValueError("webhook received log is not correlated with a push CLIENT span")
    parent = by_id.get(push["Parent ID"], {})
    if (parent.get("Name"), parent.get("Kind")) != ("SendMessage", "Server"):
        raise ValueError("push is not a child of the diagnosis SendMessage SERVER span")

    children = collections.defaultdict(list)
    for span in trace:
        children[span["Parent ID"]].append(span)
    clients = [span for span in trace if span["Name"] in ("SendMessage", "SendStreamingMessage") and span["Kind"] == "Client"]
    servers = [span for span in trace if span["Name"] in ("SendMessage", "SendStreamingMessage") and span["Kind"] == "Server"]
    if not clients or not servers:
        raise ValueError("A2A CLIENT/SERVER spans missing")
    for client in clients:
        matching = [child for child in children[client["ID"]] if child["Name"] == client["Name"] and child["Kind"] == "Server"]
        if len(matching) != 1:
            raise ValueError(f"expected one direct matching SERVER for {client['Name']}, found {len(matching)}")
    for server in servers:
        parent = by_id.get(server["Parent ID"], {})
        if (parent.get("Name"), parent.get("Kind")) != (server["Name"], "Client"):
            raise ValueError(f"unexpected or duplicate SERVER span {server['Name']}")

    streams = [span for span in trace if span["Name"] == "SendStreamingMessage"]
    if scenario == "diagnosis-failed":
        if streams or any(s["Name"].startswith("SendStreamingMessage-") for s in trace):
            raise ValueError("diagnosis failure should not start a restoration stream")
        return {"runId": run_id, "traceId": trace_id, "spanCount": len(trace), "errorSpans": error_count, "a2aPairs": len(clients),
                "streams": {}, "webhookLogMatchesPush": True}
    if collections.Counter(span["Kind"] for span in streams) != {"Client": 1, "Server": 1}:
        raise ValueError("expected exactly one CLIENT and one SERVER stream")
    if {(span["Kind"], span["service"]) for span in streams} != {
            ("Client", "complaint-waimo"), ("Server", "complaint-transport")}:
        raise ValueError("stream spans belong to unexpected services")
    counts = {}
    events_by_kind = {}
    stream_candidates = trace + linked_stream_spans
    for stream in streams:
        observed = [
            s for s in stream_candidates
            if s["Name"] in ("SendStreamingMessage-event", "SendStreamingMessage-end")
            and s["Kind"] == stream["Kind"]
            and s["service"] == stream["service"]
            and (
                (s["Trace ID"] == trace_id and s["Parent ID"] == stream["ID"])
                or (trace_id, stream["ID"]) in s["links"]
            )
        ]
        events = [child for child in observed if child["Name"] == "SendStreamingMessage-event"]
        ends = [child for child in observed if child["Name"] == "SendStreamingMessage-end"]
        if not events or len(ends) != 1:
            raise ValueError(f"missing or duplicate stream children for {stream['Kind']}")
        if any(not event["eventKey"][0] or not event["eventKey"][1] for event in events):
            raise ValueError(f"stream event type or task ID missing for {stream['Kind']}")
        events_by_kind[stream["Kind"]] = collections.Counter(event["eventKey"] for event in events)
        counts[stream["Kind"]] = {"events": len(events), "ends": len(ends)}
    if events_by_kind["Client"] != events_by_kind["Server"]:
        raise ValueError("client and server stream events do not describe the same task and updates")
    stream_ids = {stream["ID"] for stream in streams}
    all_stream_children = [s for s in trace if s["Name"] in ("SendStreamingMessage-event", "SendStreamingMessage-end")]
    if any(s["Parent ID"] not in stream_ids and not any(lt == trace_id and ls in stream_ids for lt, ls in s["links"])
           for s in all_stream_children):
        raise ValueError("orphan stream event/end span")
    return {"runId": run_id, "traceId": trace_id, "spanCount": len(trace), "linkedStreamSpans": len(linked_stream_spans),
            "errorSpans": error_count, "a2aPairs": len(clients), "streams": counts, "webhookLogMatchesPush": True}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("log_file", help="Collector detailed debug-exporter log")
    parser.add_argument("run_id", help="exact demo run ID")
    parser.add_argument("--case", choices=("success", "authorization-denied", "diagnosis-failed"), default="success")
    parser.add_argument("--isolated", action="store_true", help="fail if any span in the input is in another trace")
    args = parser.parse_args()
    print(json.dumps(verify(args.log_file, args.run_id, args.case, args.isolated), ensure_ascii=False))
