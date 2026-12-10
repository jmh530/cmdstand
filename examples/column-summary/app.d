import cmdstan : columns, readSampleFit;
import std.exception : enforce;
import std.stdio : writeln, writefln;
import summary : summarize;

void main(string[] args)
{
    enforce(args.length > 1, "Supply one or more sampling CSV paths");
    auto fit = readSampleFit(args[1 .. $]);
    double[] workspace;
    writeln("column,mean,sd,q05,median,q95");
    foreach (coefficient; fit.columns)
    {
        auto row = summarize(coefficient.draws, workspace);
        writefln("%s,%.9g,%.9g,%.9g,%.9g,%.9g", coefficient.name,
                 row.mean, row.sd, row.q05, row.median, row.q95);
    }
}
