# Add a test app to an existing project

*Prerequisites: A completed ["Create a new per-tenant extension (like AL Go) and start developing in VS Code"](GetStarted.md) scenario*

1. On **github.com**, open **Actions** on your solution, locate and select **Create a new test app** and then choose **Run workflow**. Enter values for **name**, **publisher**, and **ID range** and choose **Run workflow**

   ![Create a new test app](https://github.com/user-attachments/assets/9173c04f-1ad1-424c-8078-5ee4dda9c48a)

1. If you receive an error, stating that GitHub actions are **not allowed to create Pull Requests**, the reason for this is that your organizational settings doesn't allow the workflow to create pull requests, you can **click the link** and proceed to **create the pull request manually**:

   ![Pull request not allowed](https://github.com/user-attachments/assets/84b7f632-3895-4c52-975c-9c150e6ed997)

1. If you got this error, you can change that behavior under **Organization** -> **Settings** -> **Actions** -> **General** -> **Workflow permissions** -> Check **Allow GitHub Actions to create and approve pull requests**.

   ![Allow GitHub Actions to create and approve pull requests](https://github.com/user-attachments/assets/93454d6c-2b6a-4180-837c-a500be11f37c)

1. When the workflow is done, navigate to **Pull Requests**, **inspect the PR**, **Merge the pull request** and **Confirm the merge**

   ![Merge pull request](https://github.com/user-attachments/assets/5f268ba9-dbf5-4df6-89c7-d8cce568b25a)

1. Under **Actions**, you will see that a Merge pull request CI workflow has been kicked off

   ![Merge pull request runningimage](https://github.com/user-attachments/assets/72282e67-89bd-4e8c-b46d-25a1aa5b4e35)

1. If you wait for the workflow to complete, you will see that it fails.

   ![Fail](https://github.com/user-attachments/assets/9e8b56c9-aae9-40aa-8904-d29101d21f1c)

1. Inspecting the build, you can see the details of the error.

   ![Test failure](https://github.com/user-attachments/assets/23e5299d-12e3-46bb-a2a4-890877f5a9de)

1. To fix this, open VS Code, pull changes from the server using the sync button, open the **HelloWorld.Test.al** file and fix the test message.

   ![Bug fix](https://github.com/user-attachments/assets/cc488145-45a6-458c-8c45-3d60f8a2b5c3)

1. Stage, Commit, and Push the change. On github.com, under **Actions** you will see that your check-in caused another CI workflow to be kicked off.

   ![CI workflow](https://github.com/user-attachments/assets/8550df71-9777-45d0-89df-113c99a1ed57)

1. This time it should be passing and if you investigate the CI/CD workflow, you will see that the deploy step has been skipped as no environment existed.

   ![Success](https://github.com/user-attachments/assets/47a6f189-5322-4539-bc92-d4fcf24cbdcf)

## Disabling individual tests <a id="disabledTests"></a>

To skip specific AL test methods without disabling the entire test run, add either:

- `disabledTests.json` in a test app folder or any of its subfolders. It applies only to that app.
- `<appId>.disabledTests.json` anywhere under the AL-Go project folder, using the test app's ID from app.json. This also works for installed test apps whose source is not in the project.

Files contain an array of AL codeunit names and method names. `method` can be a string or an array:

```json
[
    { "codeunitName": "Sales Tests", "method": "PostInvoice" },
    { "codeunitName": "Purchase Tests", "method": ["PostOrder", "PostCreditMemo"] }
]
```

All matching files are combined. This convention is supported by Run-AlPipeline and the separate RunTests action. Tests are still compiled; only the listed methods are excluded from execution.

## Test isolation <a id="testIsolation"></a>

By default, all tests run with codeunit isolation: database changes are rolled back after each test codeunit, even if the test called `Commit()`. Some tests cannot run that way. For example, code that calls `StartSession` fails with *Sessions can only be started in tests that are run by a TestRunner that has TestIsolation set to Disabled*, and tests calling an API need their data to be committed.

To run these tests in your workflows, set the [RequiredTestIsolation](https://learn.microsoft.com/en-us/dynamics365/business-central/dev-itpro/developer/properties/devenv-requiredtestisolation-property) property on the test codeunit (requires runtime 16.0, Business Central 27):

```al
codeunit 50100 "My Integration Tests"
{
    Subtype = Test;
    RequiredTestIsolation = Disabled;
}
```

and enable the [useRequiredTestIsolation](settings.md#useRequiredTestIsolation) setting:

```json
{
  "useRequiredTestIsolation": true
}
```

| RequiredTestIsolation | Test runner |
| :-- | :-- |
| `None`, `Codeunit` | 130450 *Test Runner - Isol. Codeunit* |
| `Disabled` | 130451 *Test Runner - Isol. Disabled* |
| `Function` | 130450 *Test Runner - Isol. Codeunit*, with a warning. Business Central does not include a test runner with function isolation. |

Things to be aware of:

- Within a test app, test codeunits requiring `Disabled` isolation run after all other tests. Their database changes are not rolled back, so they should clean up after themselves. The changes are also visible to test apps running later in the same build. The order of the test apps can differ between builds, so a test app can fail in one build and pass in the next. Set [restoreDatabases](settings.md#restoreDatabases) to `[ "BeforeEachTestApp" ]` to start each test app with a clean database.
- A `RunTestsInBcContainer.ps1` [override](settings.md#scriptoverrides) is called once for each `RequiredTestIsolation` value used in a test app, if any of its test codeunits require `Disabled` or `Function` isolation. Pass `$parameters` on to `Run-TestsInBcContainer`, as `testRunnerCodeunitId`, `testCodeunitRange` and `requiredTestIsolation` determine which tests to run in each call.
- When [useSeparateTestAction](settings.md#useSeparateTestAction) is enabled, the built-in AlTool runner honors `RequiredTestIsolation`, including `Function`, without this setting. There, the setting only applies to `RunTestsInBcContainer.ps1` overrides. If `useSeparateTestAction.testType` is also specified, the AlTool runner skips test codeunits requiring `Disabled` or `Function` isolation.

______________________________________________________________________

[back](../README.md)
