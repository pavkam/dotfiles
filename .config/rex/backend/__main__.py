"""Rex plugin backend: python3 <this folder or a built .pyz> <plugin> <args…>.

Runs from this folder on a machine that has it (this checkout, or a bundle
on another Rex host) and as a SHA-named zipapp shipped over SSH. See
docs/backend.md.
"""
import sys

from rexbackend import main

sys.exit(main(sys.argv[1:]))
