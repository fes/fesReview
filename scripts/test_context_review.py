"""Contract tests only. Test doubles never become real review evidence."""
import contextlib
import importlib.util
import io
import json
from pathlib import Path
import tempfile
import unittest

import context_review as cr

spec = importlib.util.spec_from_file_location("gate_report", cr.ROOT/"scripts/gate-report.py")
gates = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gates)


class Contracts(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name).resolve()
        self.case = dict(binding="fixture", loops=cr.graph("spend"))
        self.records = {}

    def states(self):
        return cr.reconcile(self.case, self.records, self.folder)[0]

    def populate(self):
        for role, parents in self.case["loops"].items():
            _, receipts = cr.reconcile(self.case, self.records, self.folder)
            path = self.folder / (role + ".txt")
            path.write_text("unit test only " + role)
            kind = "automation" if role == "runtime" else "ai"
            self.records[role] = dict(
                role=role, reviewer="test-" + role, kind=kind, binding="fixture",
                result="passed", findings=[], observed="test double", synthetic=True,
                artifact=path.name, sha256=cr.digest(path.read_bytes()),
                checks=cr.expected_checks(role), parents={p: receipts[p] for p in parents},
                before=dict(fields=0, words=10, actions=2, steps=2), after=dict(fields=0, words=9, actions=2, steps=1),
                decision="Keep the consent label", unbriefed=True, hints=0, first_action="a", prediction="b", explanation="c")

    def test_missing_runtime_blocks_handoff(self):
        self.assertEqual(self.states()["runtime"], "untested")
        self.assertEqual(self.states()["verification"], "blocked")

    def test_order_and_exact_parent_receipts(self):
        self.populate()
        self.assertEqual(set(self.states().values()), {"passed"})
        self.records["cost"]["observed"] = "changed observation"
        self.assertEqual(self.states()["verification"], "stale")

    def test_stale_candidate_and_artifact(self):
        self.populate()
        (self.folder / "recovery.txt").write_text("changed")
        self.assertEqual(self.states()["recovery"], "invalid")
        self.case["binding"] = "revision"
        self.assertEqual(self.states()["runtime"], "stale")

    def test_adversarial_records(self):
        self.populate()
        for role, field, value in [
            ("orientation", "kind", "human"), ("verification", "kind", "human"), ("orientation", "hints", 1), ("orientation", "unbriefed", False),
            ("orientation", "prediction", " "), ("expert", "reviewer", "test-accessibility"),
            ("authority", "artifact", "../outside"), ("verification", "checks", {}),
            ("cost", "role", "expert"), ("runtime", "synthetic", False),
            ("orientation", "findings", ["unresolved"]), ("expert", "result", "skipped")
        ]:
            with self.subTest(role=role, field=field):
                old = self.records[role][field]
                self.records[role][field] = value
                self.assertNotEqual(self.states()["verification"], "passed")
                self.records[role][field] = old

    def test_simplicity_is_required_even_for_basic(self):
        self.populate()
        rec = self.records.pop("simplicity")
        self.assertEqual(self.states()["verification"], "blocked")
        self.records["simplicity"] = rec
        rec["after"]["steps"] = 3
        self.assertEqual(self.states()["simplicity"], "invalid")
        rec["reasons"] = {"steps": "Confirm the actual cost"}
        self.assertEqual(self.states()["simplicity"], "passed")
        self.assertEqual(self.states()["verification"], "stale")
        rec["after"]["words"] = False
        self.assertEqual(self.states()["simplicity"], "invalid")

    def test_ordinary_routes_cannot_require_an_extra_field(self):
        self.populate()
        record = self.records["simplicity"]
        record["after"]["fields"] = 1
        record["reasons"] = {"fields": "Document a necessary constraint"}
        self.assertFalse(cr.simple_trace(record))
        record["required_inputs"] = ["Specify the authorized amount"]
        self.assertTrue(cr.simple_trace(record))
        for key in ("resume-takes", "default-approval", "diagnostic-result"):
            self.case["task"] = {"id": key}
            self.assertEqual(self.states()["simplicity"], "invalid")
            self.assertEqual(self.states()["verification"], "blocked")
        record["after"]["fields"] = 0
        record["required_inputs"] = []
        record["reasons"] = {}
        self.assertEqual(self.states()["simplicity"], "passed")

    def test_empty_and_optional_paths_must_be_observed(self):
        for role, flag in (("recovery", "next_action_or_owner"),
                           ("simplicity", "discretionary_inputs_skippable"),
                           ("expert", "optional_controls_reachable")):
            self.populate()
            del self.records[role]["checks"][flag]
            self.assertEqual(self.states()[role], "invalid")
            self.assertEqual(self.states()["verification"], "blocked")

    def test_new_task_needs_comparison(self):
        r = dict(new_task=True, decision="Keep warning", after=dict(fields=0, words=10, actions=1, steps=2))
        self.assertFalse(cr.simple_trace(r))
        self.assertFalse(cr.simple_trace(dict(r, alternatives_compared=True)))
        self.assertFalse(cr.simple_trace(dict(r, before=dict(fields=0, words=0, actions=0, steps=0))))
        self.assertTrue(cr.simple_trace(dict(r, before=r["after"])))

    def test_sensitive_routes_cannot_be_downgraded(self):
        rows = cr.catalog()
        for risk, ids in {"decision": "resume-takes default-approval private-override takes",
                          "basic": "diagnostic-result", "blind": "casting listen listen-repair reading",
                          "spend": "estimate recovery cap",
                          "access": "direct pair delegate permissions disconnect connector"}.items():
            for key in ids.split():
                self.assertEqual(rows[key]["risk"], risk)

    def test_focused_development_queue_falls_back_on_shared_changes(self):
        cases = cr.plan("base","head")
        self.assertEqual(cr.affected(cases,set()),cases)
        subset = cr.affected(cases,{"studio/drive.py"})
        self.assertLess(len(subset),len(cases))
        self.assertTrue(all(k in subset for k,c in cases.items()
                            if c["task"]["gate"] in ("feedback","transport","contract")))
        self.assertEqual(cr.affected(cases,{"ios/App/ProductionStore.swift"}),cases)
        self.assertEqual(cr.affected(cases,{"removed.swift"}),cases)
        self.assertEqual(cr.affected(cases,{"studio/drive.py","studio/test_drive.py"}),subset)

    def test_no_trace_reuse(self):
        self.populate()
        cases = {"example.phone": self.case, "example.tablet": self.case}
        for key in cases:
            (self.folder/(key+".json")).write_text(json.dumps(self.records))
        with self.assertRaisesRegex(ValueError, "Reused"):
            cr.report("base", "head", self.folder, cases)

    def test_full_release_path_requires_only_automation_and_ai(self):
        # Exercise the actual catalog and aggregate gate with temporary test doubles.
        plan = cr.plan("base", "head")
        for key, case in plan.items():
            rows = {}
            for role, parents in case["loops"].items():
                path = self.folder / (key.replace(".", "_") + "_" + role + ".txt")
                path.write_text("synthetic test only " + key + role)
                row = dict(role=role, kind="automation" if role == "runtime" else "ai",
                           reviewer=role, binding=case["binding"], result="passed", findings=[],
                           observed="test double", checks=cr.expected_checks(role),
                           artifact=path.name, sha256=cr.digest(path.read_bytes()),
                           parents={p: cr.fingerprint(rows[p]) for p in parents})
                if role == "runtime":
                    row.update(synthetic=True)
                if role == "orientation":
                    row.update(unbriefed=True, hints=0, first_action="a", prediction="b", explanation="c")
                if role == "simplicity":
                    row.update(before=dict(fields=0, words=9, actions=2, steps=2), after=dict(fields=0, words=8, actions=2, steps=2),
                               decision="Keep the confirmation")
                rows[role] = row
            (self.folder / (key + ".json")).write_text(json.dumps(rows))
        results = cr.report("base", "head", self.folder)
        self.assertEqual(cr.queue(results), {})
        graph = json.loads((cr.DOC / "environment.json").read_text())
        evidence = {}
        for key, parents, _ in graph["gates"]:
            path = self.folder / (key + ".txt")
            path.write_text("gate fixture " + key)
            row = dict(candidate="head", base="base", tests=[key], reviewer="automation",
                       result="passed", artifacts={path.name: cr.digest(path.read_bytes())})
            if key in {"comprehension", "release"}:
                row["parent_digest"] = cr.fingerprint(evidence[parents[0]])
            if key == "comprehension":
                row["context_digest"] = cr.fingerprint(results)
            evidence[key] = row
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(gates.status(graph, "head", evidence, self.folder)["release"], "passed")
            (self.folder / "first-movie_phone_verification.txt").unlink()
            self.assertEqual(gates.status(graph, "head", evidence, self.folder)["release"], "blocked")

    def test_changed_parent_reopens_release(self):
        row = dict(candidate="x", tests=["y"], reviewer="a", result="passed",
                   artifacts={"trace": cr.digest(b"trace")})
        (self.folder/"trace").write_bytes(b"trace")
        evidence = {"integration": row, "release": dict(row, parent_digest=cr.fingerprint(row))}
        graph = {"gates": [["integration", [], "first"], ["release", ["integration"], "last"]]}
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(gates.status(graph,"x",evidence,self.folder)["release"], "passed")
            row["tests"] = ["changed"]
            self.assertEqual(gates.status(graph,"x",evidence,self.folder)["release"], "stale")

    def test_cross_platform_copy_flags(self):
        result = cr.context_copy.indicators(
            'Button("Choose one of the following review options")\n'
            'ui.button("Save")\nhelp="Return comments"\nText("Already sent")')
        self.assertEqual(result, dict(literals=4, actions=2, words=12, inspect_lines=[1]))

    def test_queue_only_unblocked(self):
        def queue():
            return cr.queue({"one": {"states": self.states()}})
        self.assertEqual(queue()["one"]["ready"], ["runtime"])
        self.populate()
        self.assertEqual(queue(), {})
        self.records["simplicity"]["result"] = "failed"
        self.assertEqual(queue()["one"], {"ready": [], "repair": ["simplicity"]})

    def test_specialists(self):
        for risk, extra in [("blind", "isolation"), ("spend", "cost"), ("decision", "authority")]:
            self.assertIn(extra, cr.graph(risk)["verification"])
        self.assertNotIn("cost", cr.graph("basic"))

    def test_review_scope_changes_on_rename_or_edit(self):
        for actual in ({"old": "changed"}, {"new": "old"}, {}, {"old":"old","new":"new"}):
            with self.assertRaises(ValueError):
                cr.check_index(actual, {"old":"old"})

    def test_cannot_substitute_aggregate_pass(self):
        file = self.folder/"trace"
        file.write_text("fake aggregate")
        row = dict(candidate="head",base="base",tests=["example"],reviewer="unit",
                   result="passed",artifacts={"trace": cr.digest(file.read_bytes())})
        graph = json.loads((cr.DOC/"environment.json").read_text())
        evidence = {k:row for k,_,_ in graph["gates"]}
        evidence["comprehension"] = dict(row, parent_digest=cr.fingerprint(row))
        with contextlib.redirect_stdout(io.StringIO()):
            result = gates.status(graph, "head", evidence, self.folder)
        self.assertEqual(result["comprehension"], "partial")
        self.assertEqual(result["release"], "blocked")

    def test_drive_has_no_foreground_file_transport(self):
        # Keep OAuth ephemeral. All Drive payloads must pass through the
        # delegate that can resume after suspension, even during setup.
        path = cr.ROOT/"ios/App"
        source = (path/"DeskDrive.swift").read_text()
        token, files = source.split("  struct File: Decodable", 1)
        self.assertEqual(token.count("network.data(for:"), 1)
        self.assertNotRegex(files, r"(?:network|URLSession\.shared)\.(?:data|download|upload)\(")
        service = (path/"DriveTransfers.swift").read_text()
        self.assertIn("URLSessionConfiguration.background(", service)
        self.assertIn("session.uploadTask(with: request, fromFile: file)", service)
        self.assertIn("session.downloadTask(with: request)", service)

    def test_no_checkout_evidence(self):
        with self.assertRaises(ValueError):
            cr.external(cr.DOC)


class Journeys(unittest.TestCase):
    pass


def check_case(case):
    def test(self):
        seen = set()
        for key, parents in case["loops"].items():
            self.assertLessEqual(set(parents), seen)
            self.assertNotIn(key, seen)
            seen.add(key)
        self.assertTrue({"orientation", "consequence", "recovery", "accessibility", "simplicity", "expert"}
                        <= set(case["loops"]["verification"]))
        packet = cr.packet(case, "orientation")
        self.assertEqual(set(packet), {"goal", "platform", "prompt"})
        self.assertNotIn(case["task"]["success"], json.dumps(packet))
        diagram = cr.diagram(case["task"]["risk"])
        for role, parents in case["loops"].items():
            self.assertIn(role + " -. fail .-> repair", diagram)
            for parent in parents:
                self.assertIn(parent + " --> " + role, diagram)
        self.assertIn("change", cr.packet(case, "recovery"))
        self.assertNotIn("novice", case["loops"])
        self.assertNotIn("Human", diagram)
        self.assertEqual(set(case["loops"]["verification"]), seen - {"runtime", "verification"})
        self.assertEqual(cr.reconcile(case, {}, cr.ROOT)[0]["verification"], "blocked")
    return test


for name, entry in cr.plan("base", "candidate").items():
    setattr(Journeys, "test_" + name.replace(".", "_").replace("-", "_"), check_case(entry))
