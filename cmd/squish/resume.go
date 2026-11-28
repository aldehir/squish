package main

import (
	"fmt"
	"os"
	"os/exec"

	"github.com/spf13/cobra"

	"github.com/aldehir/squish/internal/rpc"
)

// resumeCommand runs what a restored pane is to resume: the daemon
// starts it in such a pane, as the pane's command or from the pane's
// shell, and it asks the daemon for the command (pane.resume) and
// becomes it. The command comes as its arguments and is started from
// them: no shell reads any of it.
func resumeCommand() *cobra.Command {
	return &cobra.Command{
		Use:   "resume [pane]",
		Short: "Run the program a restored pane had, as it reported it could be started again",
		Long: "A program that can be started again where it left off (an editor with its\n" +
			"session, an agent with its conversation) can say so to its terminal: the\n" +
			"Program Resume Protocol, OSC 7577. Every pane has a token for it in\n" +
			"OSC7577_TOKEN (squish help env), and a program that knows the protocol reports\n" +
			"the command that resumes it, signed with the token, and reports again as that\n" +
			"changes. squish keeps the last report of each pane (squish pane info shows it)\n" +
			"until its program clears it or exits.\n\n" +
			"When the daemon comes back from its saved layout (after squish upgrade, or a\n" +
			"crash), a pane with a report is relaunched to run it, and its first line says\n" +
			"with what. This command is what runs it, in the pane: it asks the daemon for\n" +
			"the pane's command, once, and starts it in the directory it reported, or where\n" +
			"it was running. With nothing to resume it does nothing.\n\n" +
			"Where the program was the pane's own command, the relaunched pane runs this in\n" +
			"its place. Where it ran under the pane's shell, the shell starts first, so that\n" +
			"its startup files run, and then runs this: PowerShell and cmd are started to,\n" +
			"and bash and zsh do from squish shell-integration, at their first prompt. A\n" +
			"pane whose shell is another, or was started with a command of its own, comes\n" +
			"back as a bare shell; so does one whose reported directory is gone.\n\n" +
			"The command's first word is looked up on this shell's PATH, not the\n" +
			"reporter's, and its arguments reach it exactly as reported. A batch file\n" +
			"(.cmd, .bat) is only run with arguments cmd.exe reads as plain text.\n\n" +
			"resume = {enabled = false} in init.lua turns all of it off: panes get no\n" +
			"token, and nothing is resumed. A daemon running elevated, or as root, has it\n" +
			"off unless enabled = true.",
		Args: cobra.MaximumNArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			id, err := paneOnly(args)
			if err != nil {
				return err
			}
			var r rpc.PaneResumeResult
			if err := call(rpc.PaneResume, rpc.PaneParams{ID: id}, &r); err != nil {
				return err
			}
			if jsonOut {
				return printJSON(r)
			}
			if len(r.Argv) == 0 {
				return nil
			}
			return runResumed(r.Argv, r.Cwd)
		},
	}
}

// runResumed becomes the command argv, in cwd if it names one. It
// returns only if the command couldn't be started.
func runResumed(argv []string, cwd string) error {
	// For the shell's integration, not for what runs here.
	os.Unsetenv("SQUISH_RESUME")
	if cwd != "" {
		if err := os.Chdir(cwd); err != nil {
			return fmt.Errorf("resume: %w", err)
		}
	}
	// A bare name is found on PATH as it is here, and never in the
	// directory itself.
	path, err := exec.LookPath(argv[0])
	if err != nil {
		return fmt.Errorf("resume: %w", err)
	}
	return execProgram(path, argv)
}
