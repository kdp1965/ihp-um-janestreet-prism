"""LibreLane plugin: global placement with a cap on how tightly the placer's routability mode may pack the block.

OpenROAD's global_placement has -routability_max_density; LibreLane 3 has no variable for it, and without it the
mode raises the density it places to as far as 99% (gpl_capped.tcl says what that does to a full block).

How a Tiny Tapeout project uses it (no installation: LibreLane imports every module on the Python path whose name
starts with librelane_plugin_, and both the GDS action and tt_tool.py run it from the repository's root):

  1. Put this file and gpl_capped.tcl in the repository's root.
  2. In src/config.json:

         "PL_ROUTABILITY_DRIVEN": true,
         "PL_ROUTABILITY_MAX_DENSITY_PCT": 92,
         "meta": { "version": 1,
                   "substituting_steps": { "OpenROAD.GlobalPlacement": "Project.CappedGlobalPlacement" } }

     ("meta" may already be there with a "flow" and other substitutions: add the one line.  Substitutions are
     applied in the order written, and a later one must name a step by what it is THEN: to put a step after this
     one, write "+Project.CappedGlobalPlacement", not "+OpenROAD.GlobalPlacement".)

The step's directory in a run is then NN-project-cappedglobalplacement; scripts that look for the global
placement step by name must look for *globalplacement (and leave out *globalplacementskipio).
"""
import os
from decimal import Decimal
from typing import Optional

from librelane.config import Variable
from librelane.steps import Step
from librelane.steps.openroad import GlobalPlacement


@Step.factory.register()
class CappedGlobalPlacement(GlobalPlacement):
    id = "Project.CappedGlobalPlacement"
    name = "Global Placement (routability mode held to a density)"

    config_vars = GlobalPlacement.config_vars + [
        Variable("PL_ROUTABILITY_MAX_DENSITY_PCT", Optional[Decimal],
                 "The highest density the placer's routability mode may raise its target to; unset leaves OpenROAD's own 99%.",
                 units="%"),
        Variable("PL_ROUTABILITY_MAX_LAYER", Optional[str],
                 "Top layer the routability mode's congestion estimate may use (unset: RT_MAX_LAYER); see gpl_capped.tcl.", default=None),
        Variable("PL_ROUTABILITY_MAX_INFLATION_RATIO", Optional[Decimal],
                 "OpenROAD's -routability_max_inflation_ratio for the routability mode (unset: OpenROAD's 2.5).", default=None),
    ]

    def get_script_path(self):
        return os.path.join(os.path.dirname(os.path.abspath(__file__)), "gpl_capped.tcl")
