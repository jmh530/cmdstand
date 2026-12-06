import cmdstan.csv : readSampleCsv;
import cmdstan.json : writeStanJson;
import cmdstan.mir : asSlice, asStanArray;
import mir.ndslice.dynamic : transposed;
import mir.ndslice.slice : sliced;
import std.array : appender;
import std.exception : enforce;
import std.json : parseJSON;

void main(string[] args)
{
    auto columns = [1, 4, 2, 5, 3, 6].sliced(3, 2);
    auto json = appender!string;
    writeStanJson(json, ["X": columns.transposed.asStanArray]);
    enforce(parseJSON(json.data) == parseJSON(`{"X":[[1,2,3],[4,5,6]]}`),
            "Expected input in logical row order");

    auto chain = readSampleCsv(args[1]);
    auto matrices = chain.variable("m").asSlice[0 .. $, 0 .. $, 0 .. $];
    enforce(matrices.shape == [2, 2, 3], "Expected [draw, row, column]");
    foreach (draw; 0 .. 2)
        foreach (row; 0 .. 2)
            foreach (column; 0 .. 3)
                enforce(matrices[draw, row, column] == 100 * draw + 10 * (row + 1) + column + 1,
                        "Unexpected matrix coordinate");
}
