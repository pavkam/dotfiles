"""What Mesh needs from the program that runs the agents.

Only an implementation of Backend knows panes, processes and how to type.
Mesh itself keeps two opaque strings for each agent:

- the endpoint, NAME:ID, where the ID tells the agents of one computer apart
- the owner, PROGRAM/PID with an optional :THREAD, the running agent that joined

Remote requests never supply an endpoint, a PID, a thread ID, or a command to
execute. Rex is the only backend for now.
"""
from typing import NamedTuple

from . import MeshError


class Gone(MeshError):
    """The registered agent has definitely stopped."""


class Unconfirmed(MeshError):
    """The line may have reached the agent."""


class Found(NamedTuple):
    """The agent that asked to join."""
    endpoint: str
    owner: str
    label: str
    workspace: str
    # Whether the kernel confirmed that the command runs in this agent.
    proven: bool


class Backend:
    name = ""

    def require(self):
        """Raise MeshError when the backend is not installed."""
        raise NotImplementedError

    def claims(self):
        """What the calling shell says about its agent. Runs in the command, not in the daemon."""
        raise NotImplementedError

    def hosts(self):
        """SSH destinations by host name, or None when they are unknown right now."""
        raise NotImplementedError

    def proves(self, owner, caller):
        """Whether the caller is the agent that joined as owner."""
        raise NotImplementedError

    async def find(self, caller, endpoint=None):
        """The agent that runs a command, as Found. An endpoint is the caller's own word for where it is."""
        raise NotImplementedError

    async def check(self, endpoint, owner):
        """Raise Gone when the agent that joined has stopped."""
        raise NotImplementedError

    async def notify(self, endpoint, owner, line):
        """Submit one line to the agent, by the way that suits it best.

        Returns delivered or queued, held when the agent's pane was left alone, or retry when it was not but
        the line is not there any more. Raises Unconfirmed when the line may have arrived, and any other
        MeshError when it was not even tried."""
        raise NotImplementedError

    async def ask(self, endpoint, owner, line):
        """Like notify, but always in the pane itself, so that only the agent in it reads the line."""
        raise NotImplementedError

    async def screen(self, endpoint, owner, lines):
        """The last visible lines of the agent's screen."""
        raise NotImplementedError


def load():
    from .rex import Rex
    return Rex()
