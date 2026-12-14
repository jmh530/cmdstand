/++ Import `cmdstan` to compile a Stan model, run inference or read existing CmdStan output.

    $(UL
      $(LI Select a $(MODLINK installation.html#CmdStan, CmdStan installation), compile a model,
           or open a saved $(MODLINK model.html#CompiledModel, executable). Supply
           $(MODLINK json.html, native D data or a JSON file).)
      $(LI Configure $(MODLINK sampling.html#SampleOptions, sampling) and $(MODLINK hmc.html, HMC options).
           Inspect $(MODLINK posterior.html, variables across chains), $(MODLINK csv.html, per-chain draws)
           and $(MODLINK diagnostics.html, sampler diagnostics).)
      $(LI Check $(MODLINK convergence.html, convergence diagnostics) such as R-hat, effective sample size
           and Monte Carlo standard error for a scalar parameter across chains.)
      $(LI Use $(MODLINK optimization.html, optimization) for a point estimate or obtain approximate
           draws with $(MODLINK variational.html, ADVI), $(MODLINK pathfinder.html, Pathfinder) or
           $(MODLINK laplace.html, Laplace approximation). See $(MODLINK inference.html, process settings and logs).)
      $(LI Run $(MODLINK generated_quantities.html, generated quantities) with retained fitted CSVs.
           Set `SampleOptions.outputDir` before sampling to reuse the draws in a later session.)
    )
    Macros:
        MODLINK = $(LINK2 cmdstan.$1,$2)
+/
module cmdstan;

public import cmdstan.convergence;
public import cmdstan.csv;
public import cmdstan.diagnostics;
public import cmdstan.installation;
public import cmdstan.json;
public import cmdstan.model;
public import cmdstan.laplace;
public import cmdstan.inference;
public import cmdstan.optimization;
public import cmdstan.pathfinder;
public import cmdstan.posterior;
public import cmdstan.variational;
public import cmdstan.sampling;
public import cmdstan.generated_quantities;
