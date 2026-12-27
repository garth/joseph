// A reporter for `node --test` that writes the run's counts as one line of
// JSON, for .github/javascript-tests.sh. The counts are the runner's own:
// nothing a test prints can change them.
export default async function* summary(source) {
  for await (const event of source) {
    // The summary with no file is the one for the whole run.
    if (event.type === "test:summary" && event.data.file === undefined) {
      yield JSON.stringify({ ...event.data.counts, success: event.data.success }) + "\n";
    }
  }
}
