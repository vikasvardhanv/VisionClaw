"""Run on Thor: python3 test_chairman_grounding.py. Fails if grounding data is missing or the old invented numbers return."""
import chairman_executive as ce

snap = ce.live_snapshot(max_age=0)
for key in ("THOR_GPU:", "THOR_MODELS_LOADED:", "VPS_UP:", "VPS_CONTAINERS_RUNNING:", "COOLIFY:"):
    assert key in snap, f"snapshot missing {key}"
assert "FAILED" not in snap, "SSH to the VPS failed"
ok, _, summary = ce.execute_chairman_intent("how is the vps")
assert ok and "13 of 20" not in summary, summary
print("grounding ok\n" + snap.splitlines()[0])
