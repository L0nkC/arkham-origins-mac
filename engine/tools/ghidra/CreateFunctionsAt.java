// Creates functions at addresses Ghidra's analysis missed (code reached only through function pointers,
// found at run time as interpreter fallbacks). Args: <file with one hex address per line>
//@category BYOG
import java.nio.file.*;
import ghidra.app.script.GhidraScript;
import ghidra.app.cmd.disassemble.DisassembleCommand;
import ghidra.app.cmd.function.CreateFunctionCmd;
import ghidra.program.model.address.*;
import ghidra.program.model.listing.*;

public class CreateFunctionsAt extends GhidraScript {
    @Override public void run() throws Exception {
        for (String line : Files.readAllLines(Paths.get(getScriptArgs()[0]))) {
            line = line.trim(); if (line.isEmpty()) continue;
            Address a = toAddr(Long.decode(line));
            FunctionManager fm = currentProgram.getFunctionManager();
            if (fm.getFunctionAt(a) != null) { println("exists " + a); continue; }
            if (currentProgram.getListing().getInstructionAt(a) == null) {
                Data d = currentProgram.getListing().getDefinedDataContaining(a);
                if (d != null) currentProgram.getListing().clearCodeUnits(d.getMinAddress(), d.getMaxAddress(), false);
                new DisassembleCommand(a, null, true).applyTo(currentProgram, monitor);
            }
            CreateFunctionCmd cmd = new CreateFunctionCmd(null, a, null, ghidra.program.model.symbol.SourceType.ANALYSIS);
            boolean ok = cmd.applyTo(currentProgram, monitor);
            println((ok ? "created " : "FAILED  ") + a + (ok ? "" : " " + cmd.getStatusMsg()));
        }
    }
}
