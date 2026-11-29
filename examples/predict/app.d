import cmdstan;
import std.exception : enforce;
import std.stdio : writeln;

void main(string[] args)
{
    enforce(args.length >= 3, "Usage: predict-demo predict.stan chain1.csv [chain2.csv ...]");
    struct Prediction { int trials; }
    auto model = CmdStan.discover().compile(args[1]);
    scope (exit) model.close();
    GeneratedQuantitiesOptions options;
    options.run.seed = 1234;
    auto predictions = model.generateQuantities(Prediction(20), args[2 .. $], options);
    foreach (i, group; predictions.groups)
        writeln("First predicted success count for input ", i + 1, ": ", group.column("successes")[0]);
}
