/++ CmdStanD public interface. Import $(D cmdstan) for the core library.

    Start with $(LINK2 installation.html, CmdStan.discover) or $(D CmdStan.at),
    then compile a Stan source file or $(LINK2 model.html, open a compiled executable).
    Pass a native named object or a borrowed $(LINK2 json.html, JsonFile) as model data.

    $(UL
      $(LI $(LINK2 sampling.html, Sampling), $(LINK2 hmc.html, sampler options) and process supervision.)
      $(LI $(LINK2 posterior.html, Fit-level variables), $(LINK2 csv.html, per-chain draw views and CSV readers)
           and $(LINK2 diagnostics.html, sampler diagnostics).)
      $(LI $(LINK2 optimization.html, Optimization), $(LINK2 variational.html, ADVI),
           $(LINK2 pathfinder.html, Pathfinder) and $(LINK2 laplace.html, standalone Laplace approximation).)
      $(LI $(LINK2 inference.html, Method process settings), cancellation and retained artifacts.)
      $(LI $(LINK2 generated_quantities.html, Standalone generated quantities) for posterior predictions.)
    )
+/
module cmdstan;

public import cmdstan.csv;
public import cmdstan.diagnostics;
public import cmdstan.installation;
public import cmdstan.json;
public import cmdstan.model;
public import cmdstan.inference;
public import cmdstan.optimization;
public import cmdstan.variational;

public import cmdstan.posterior;
public import cmdstan.pathfinder;
public import cmdstan.laplace;
public import cmdstan.sampling;
public import cmdstan.generated_quantities;
