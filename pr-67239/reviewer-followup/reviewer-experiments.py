#!/bin/sh
""":"
exec python3 "$0" "$@"
":"""
import hashlib
import json
from pathlib import Path
import subprocess
import xml.etree.ElementTree as ET

root = Path("/opt/reviewer")
server = root / "server"
out = root / "evidence"
out.mkdir(exist_ok=True)
service = server / "apps/dav/lib/CalDAV/Reminder/ReminderService.php"
test = server / "apps/dav/tests/unit/CalDAV/Reminder/ReminderServiceTest.php"
original = service.read_text()
test_original = test.read_text()
results = []


def run(name, expected, extra=None):
    command = ["php", "-d", "memory_limit=512M", "lib/composer/bin/phpunit",
               "--fail-on-warning", "--fail-on-risky", "--colors=never",
               "--testdox", "--log-junit", str(out / (name + ".xml")),
               "-c", "tests/phpunit-autotest.xml"]
    command += extra or ["apps/dav/tests/unit/CalDAV/Reminder"]
    result = subprocess.run(command, cwd=server, text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    (out / (name + ".log")).write_text("$ " + " ".join(command) + "\n" + result.stdout)
    report = ET.parse(out / (name + ".xml"))
    cases = [{"name": t.attrib["name"],
              "failed": t.find("failure") is not None,
              "error": t.find("error") is not None}
             for t in report.iter("testcase")]
    results.append({"name": name, "exit": result.returncode, "cases": cases})
    print(name, "exit", result.returncode, "cases", len(cases),
          "failures", sum(c["failed"] for c in cases), flush=True)
    if result.returncode != expected:
        raise RuntimeError(f"{name}: expected exit {expected}, got {result.returncode}\n{result.stdout[-6000:]}")
    if expected == 1 and not any(c["failed"] for c in cases):
        raise RuntimeError(f"{name}: failure must be assertion-based, not an infrastructure error")


try:
    run("committed-pr", 0)
    # Each mutation changes filtering only; it leaves corrected storage untouched.
    for name, anchor, old, new in [
        ("mutation-exception-filter", "foreach ($recurrenceExceptions as $recurrenceException)",
         "$diff = $now->diff($triggerTime);",
         "$diff = $now->diff($valarm->getEffectiveTriggerTime());"),
        ("mutation-master-filter", "while ($iterator->valid() && count($processedAlarms)",
         "$diff = $now->diff($triggerTime);",
         "$diff = $now->diff($valarm->getEffectiveTriggerTime());"),
        ("mutation-next-filter", "private function deleteOrProcessNext(",
         "$diff = $now->diff($triggerTime);",
         "$diff = $now->diff($valarm->getEffectiveTriggerTime());"),
    ]:
        begin = original.index(anchor)
        position = original.index(old, begin)
        changed = original[:position] + original[position:].replace(old, new, 1)
        service.write_text(changed)
        (out / (name + ".patch")).write_text(
            f"Filtering-only experiment, not a PR change.\nAnchor: {anchor}\n- {old}\n+ {new}\n")
        run(name, 1)
        service.write_text(original)
    service.write_text((root / "ReminderService.before.php").read_text())
    run("upstream-service", 1)
    service.write_text(original)
    # Additional experiment-only cases, explicitly not claimed as committed tests.
    marker = "\t\treturn $cases;"
    assert test_original.count(marker) == 1
    additions = """
\t\t$cases['EXPERIMENT Outlook FLE'] = ['DTSTART;TZID=FLE Standard Time:20230204T090000', 'TRIGGER:-PT1H', '2023-02-04T06:00:00Z', '2023-02-03T00:00:00Z', false, 'Europe/Helsinki'];
\t\t$cases['EXPERIMENT zoned start floating end'] = ["DTSTART;TZID=Europe/Vienna:20230204T090000\\nDTEND:20230204T100000", 'TRIGGER;RELATED=END:-PT1H', '2023-02-04T20:00:00Z'];
\t\t$cases['EXPERIMENT floating start zoned end'] = ["DTSTART:20230204T090000\\nDTEND;TZID=Europe/Vienna:20230204T100000", 'TRIGGER;RELATED=END:-PT1H', '2023-02-04T08:00:00Z'];
"""
    augmented = test_original.replace(marker, additions + marker)
    test.write_text(augmented)
    (out / "experiment-only-additions.txt").write_text(
        "Not committed to PR. Appended to provideAlarmTimeZones() only for this experiment:\n" + additions)
    run("additional-experiments", 1, [
        "--filter", "EXPERIMENT", "apps/dav/tests/unit/CalDAV/Reminder/ReminderServiceTest.php"])
    service.write_text((root / "ReminderService.before.php").read_text())
    run("additional-upstream", 1, [
        "--filter", "EXPERIMENT", "apps/dav/tests/unit/CalDAV/Reminder/ReminderServiceTest.php"])
    service.write_text(original)
    test.write_text(test_original)
    run("restored-pr", 0)
finally:
    service.write_text(original)
    test.write_text(test_original)
    (out / "experiment-results.json").write_text(json.dumps(results, indent=2))
    (out / "source-restoration.json").write_text(json.dumps({
        "service_restored": service.read_text() == original,
        "test_restored": test.read_text() == test_original,
        "service_sha256": hashlib.sha256(service.read_bytes()).hexdigest(),
        "test_sha256": hashlib.sha256(test.read_bytes()).hexdigest()
    }, indent=2))
print("EXPERIMENTS_COMPLETE")
