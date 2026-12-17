"""Report non-fatal Collector configuration issues on the Ansible controller."""

from ansible.plugins.action import ActionBase


class ActionModule(ActionBase):
    _requires_connection = False

    def run(self, tmp=None, task_vars=None):
        result = super().run(tmp, task_vars)
        result["warnings"] = [self._task.args["msg"]]
        return result
