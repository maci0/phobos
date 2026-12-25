import os
import sys

# The tests can then import ``api_scanner`` when pytest runs in the root of the
# checkout or in tools/.
_TOOLS = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
if _TOOLS not in sys.path:
    sys.path.insert(0, _TOOLS)
