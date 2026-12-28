"""What Mesh needs from the program that runs the agents.

Only an implementation of Backend knows panes, processes and how to type. None
looks at what a pane shows.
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
        """The other computers, each with what reach takes, by host name. None when they are unknown right now."""
        raise NotImplementedError

    def reach(self, host):
        """An async context with the streams to the socket of Mesh on another computer."""
        raise NotImplementedError

    async def wake(self, host):
        """Start Mesh on another computer, unless someone stopped it there."""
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
        """Give the agent one line, by the way that suits it best. Raises MeshError when that failed."""
        raise NotImplementedError

    async def type(self, endpoint, owner, line):
        """Like notify, but always in the pane itself, so that only the agent in it reads the line."""
        raise NotImplementedError


def load():
    from .rex import Rex
    return Rex()
