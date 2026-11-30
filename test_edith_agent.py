"""Run on Thor: python3 test_edith_agent.py. Checks the safety gate, then one live task end to end."""
import edith_agent as ea

assert ea.is_read_only("docker ps | grep Up") and ea.is_read_only("git status")
assert not ea.is_read_only("git push origin main") and not ea.is_read_only("echo hi > f.txt")
assert not ea.is_read_only("docker restart abc") and not ea.is_read_only("ls $(rm x)")
assert ea.run_command("vps", "rm -rf /")["error"].startswith("blocked")
assert ea.run_command("thor", "cat ~/.env")["error"].startswith("blocked")

r = ea.run_command("thor", "touch /tmp/edith_test.txt")
assert r["status"] == "needs_confirmation"
assert ea.handle_confirmation("what time is it") is None            # unrelated text keeps it pending
assert "Done" in ea.handle_confirmation("yes do it")
assert ea.run_command("thor", "ls /tmp/edith_test.txt")["exit_code"] == 0
ea.run_command("thor", "rm /tmp/edith_test.txt"); ea.handle_confirmation("yes")

ea._monitor_once()
assert ea._state["vps_ok"] and "MONITOR" in ea.monitor_summary()
answer, trace = ea.run_agent([{"role": "user", "content": "how much free disk space does the vps have"}])
assert trace and trace[0]["tool"] == "vps_exec", trace
print("ok:", answer)
