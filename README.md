<h1 align="center">Feature Flags with AWS AppConfig</h1>

<p align="center">
  <strong>How a Spring Boot service reads feature flags from AWS AppConfig.</strong><br>
  Design notes with code excerpts. The application runs on AWS ECS and refreshes its flags when an SQS message reports a step in a flag deployment.
</p>

<p align="center">
  <img alt="Spring Boot" src="https://img.shields.io/badge/Spring_Boot-6DB33F?logo=springboot&logoColor=white">
  <img alt="AWS AppConfig" src="https://img.shields.io/badge/AWS_AppConfig-FF9900">
  <img alt="Terraform" src="https://img.shields.io/badge/Terraform-844FBA?logo=terraform&logoColor=white">
</p>

<p align="center">
  <a href="#how-it-works">How it works</a> ·
  <a href="#application-code">Application code</a> ·
  <a href="#example-flags">Example flags</a> ·
  <a href="#considerations">Considerations</a> ·
  <a href="#limits">Limits</a> ·
  <a href="AGENTS.md">For agents</a>
</p>

**Status:** design notes with code excerpts. Not a runnable project: the Java and Terraform here are extracts and do not build as a standalone project. See [Limits](#limits).

**Stack:** Java, Spring Boot, AWS SDK for Java v2, Terraform, AWS AppConfig, SQS, CloudWatch.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/flow-dark.svg">
    <img src="docs/flow-light.svg" width="560" alt="Animated diagram. On the left is AWS: a flag deployment in AppConfig sends an event to the queue, and AppConfig gives a session token and flag data when asked. In the middle is the Spring Boot service, whose code is the excerpts in impl/: listener, poller, polling task, flag state and observers. The listener ignores an event whose IDs do not match. The poller calls cancel on the session in progress, asks AppConfig for a session token and starts a polling task. The polling task asks AppConfig for flag data. New data replaces the flag state in memory and the observers get the new state. The task waits and asks again, and polling ends on an empty response. Known gap: the cancel cuts the wait short and does not end the loop. These are design notes with code excerpts that do not build as a standalone project.">
  </picture>
</p>

The dots are illustrations, not a replay of real deployments. [How it works](#how-it-works) and [Limits](#limits) say the same in text.

## What it shows

- **A refresh started by a message.** AppConfig's SQS extension sends an event at each deployment action point: [`infra/appconfig-sqs.tf`](infra/appconfig-sqs.tf). The listener checks the event is for this application and starts a polling session: [`impl/AppConfigListener.java`](impl/AppConfigListener.java).
- **Polling by AppConfig's rules.** A session polls until the response is empty. A new event cancels the session in progress and starts another, with one [known gap](#limits): [`impl/AppConfigPoller.java`](impl/AppConfigPoller.java), [`impl/AppConfigPollingTask.java`](impl/AppConfigPollingTask.java).
- **Flag state kept apart from decision points.** One service holds the flags in memory and tells observers when they change: [`impl/AppConfigsService.java`](impl/AppConfigsService.java).
- **Rollback on a CloudWatch alarm.** The AppConfig environment monitors an alarm on `ERROR` log lines. If the alarm is triggered during a deployment, AppConfig rolls the configuration back: [`infra/appconfig.tf`](infra/appconfig.tf), [`infra/alarms.tf`](infra/alarms.tf), [`infra/iam.tf`](infra/iam.tf).

## How it works

The code excerpts are in two folders:

- [`impl/`](impl/): the code a Spring Boot application needs to interact with AWS AppConfig.
- [`infra/`](infra/): Terraform for a feature flag set-up with AWS AppConfig. It has the AppConfig application, environment, configuration profiles and extension association, and the IAM permissions.

The application itself and its ECS task definition are not included here.

### Vanilla behaviour

The application sets up a client-side AppConfig session and intermittently polls for updates to feature flag data.

- When the response returns data, the server-side data has been updated and your app should reflect that.
- When the response is empty, you already have the latest data.

### AppConfig integrated with AWS messaging

AWS AppConfig has [extension](https://docs.aws.amazon.com/appconfig/latest/userguide/working-with-appconfig-extensions-about-predefined.html) functionality that can integrate the AppConfig workflow with other AWS services such as [SQS](https://docs.aws.amazon.com/appconfig/latest/userguide/working-with-appconfig-extensions-about-predefined-notification-sqs.html) and [SNS](https://docs.aws.amazon.com/appconfig/latest/userguide/working-with-appconfig-extensions-about-predefined-notification-sns.html), and with external services such as [Jira](https://aws.amazon.com/blogs/mt/tracking-feature-flags-in-jira-with-aws-appconfig/).

The AppConfig [configuration](infra/appconfig-sqs.tf) in the example code is integrated with the SQS extension. It sends messages to the `cc-poc-appconfig` SQS queue for these AppConfig action points:

- `ON_DEPLOYMENT_START`
- `ON_DEPLOYMENT_STEP`
- `ON_DEPLOYMENT_BAKING`
- `ON_DEPLOYMENT_COMPLETE`
- `ON_DEPLOYMENT_ROLLED_BACK`

The application must then request the latest data from AppConfig.

> [!IMPORTANT]
> Although AppConfig can integrate with AWS messaging, the vanilla polling rules must still be followed.

This is the client application behaviour:

1. An event is detected in the application.
2. The application starts an asynchronous polling session.
3. The application polls until no data is returned in the response.
4. Polling ends.

If an event arrives while polling is in progress, the current polling session is cancelled and a new one is started.

The sequence below follows the code in [impl/](impl/).

```mermaid
sequenceDiagram
    participant AC as AWS AppConfig
    participant Ext as SQS extension
    participant Q as SQS queue
    participant L as AppConfigListener
    participant P as AppConfigPoller
    participant T as AppConfigPollingTask
    participant S as AppConfigsService
    participant O as Observers

    AC->>Ext: Flag deployment reaches an action point
    Ext->>Q: Send event message
    Q->>L: Deliver message
    L->>L: Check application, environment and profile IDs
    opt Event is for this application
        L->>P: pollAppConfigData()
        P->>P: Cancel any earlier polling session
        P->>AC: StartConfigurationSession
        AC-->>P: Initial token
        P->>T: Start async polling session
        loop Until the response is empty
            T->>AC: GetLatestConfiguration(token)
            AC-->>T: Data, next token, poll interval
            T->>S: processConfigData(data)
            alt Data returned
                S->>S: Replace in-memory flag state
                S->>O: apply(flag state)
                S-->>T: true
                T->>T: Wait for the poll interval
            else Empty response
                S-->>T: false
            end
        end
    end
```

Known gap: cancelling a session interrupts its thread, but the polling loop in [AppConfigPollingTask](impl/AppConfigPollingTask.java) does not exit on interrupt.

## AppConfig resources

To configure AWS AppConfig to work with your application, you set up three types of resources:

- **Application**: an organizational construct like a folder.
- **Environment**: a logical deployment group of an AppConfig application, for example `dev` or `preprod`. You can configure Amazon CloudWatch alarms for each environment. The system monitors alarms during a configuration deployment. If an alarm is triggered, the system rolls back the configuration.
- **Configuration profile**: a set of configurations or feature flags. There are two types:
  - **Feature Flags**: a predefined format for defining feature flags. Configs are stored in AppConfig storage and validated against a predefined schema.
  - **Freeform**: configurations in YAML, JSON or text. They can be stored in S3, Systems Manager or Parameter Store. Validators need to be configured manually.

For this [example](infra/appconfig.tf) we defined the following resources:

- 1 application
- 1 environment (dev)
- 2 configuration profiles (sandbox and live)

The application running in ECS must listen for SQS messages and retrieve AppConfig data. For that, the service's ECS task role needs an IAM policy.

<details>
<summary><strong>IAM policy for the ECS task role</strong></summary>

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "appconfig:GetLatestConfiguration",
        "appconfig:StartConfigurationSession",
        "sqs:GetQueueUrl",
        "sqs:DeleteMessage",
        "sqs:ReceiveMessage",
        "sqs:GetQueueAttributes"
      ],
      "Resource": "*"
    }
  ]
}
```

</details>

To allow AppConfig deployment rollbacks triggered by CloudWatch alarms, configure the [IAM roles and policy](infra/iam.tf#L38-L76) below. The alarm is in [`infra/alarms.tf`](infra/alarms.tf). It watches the service's log group for lines that match `ERROR`.

<details>
<summary><strong>Terraform for the rollback role and policy</strong></summary>

```hcl
resource "aws_iam_policy" "cc_poc_rollback" {
  name        = "cc-poc-rollback-policy"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = ["cloudwatch:DescribeAlarms"]
        Effect   = "Allow"
        Resource = "*"
      },
    ]
  })
}

resource "aws_iam_role" "cc_poc_rollback" {
  name = "cc-poc-rollback-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = "sts:AssumeRole"
        Effect = "Allow"
        Sid    = ""
        Principal = {
          Service = "appconfig.amazonaws.com"
        }
      },
    ]
  })
}

resource "aws_iam_role_policy_attachment" "cc_poc_rollback" {
  policy_arn = aws_iam_policy.cc_poc_rollback.arn
  role       = aws_iam_role.cc_poc_rollback.name
}
```

</details>

When deployed, check the [AppConfig console](https://eu-central-1.console.aws.amazon.com/systems-manager/appconfig/?region=eu-central-1).

| ![AppConfig console showing the cc-poc-app application with its sandbox and live feature flag profiles](assets/images/appconfig1.png) | ![AppConfig console showing the Environments tab with the dev environment ready for deployment](assets/images/appconfig2.png) | ![AppConfig console showing the badFeature, newPersonFeature and logLevels flags in the sandbox profile, all enabled](assets/images/appconfig3.png) |
| --- | --- | --- |
| **Config Profiles & Feature Flags** | **Environments** | **Flags** |

## Application code

The example code in this guide adds feature flag functionality to a sample client. The following libraries were used:

| Dependency | Maven library | Description |
| --- | --- | --- |
| [AppConfigData](https://sdk.amazonaws.com/java/api/latest/software/amazon/awssdk/services/appconfigdata/package-summary.html) | `appconfigdata` | The client classes for communicating with AppConfig Data. This package is from the [AWS SDK v2](https://github.com/aws/aws-sdk-java-v2), which Amazon recommends using going forward. Do not use the older v1 libraries. |
| [Spring Cloud for AWS Messaging Starter](https://www.baeldung.com/spring-cloud-aws-messaging) | `spring-cloud-starter-aws-messaging` | AWS SQS (Simple Queue Service) and SNS (Simple Notification Service) messaging support |
| [Jackson Databind](https://github.com/FasterXML/jackson-databind) | `jackson-databind` | General-purpose data-binding functionality |

The implementation consists of:

- a [listener](impl/AppConfigListener.java#L30) that listens for SQS events associated with the AppConfig configuration
- a [service](impl/AppConfigRequestService.java) that can retrieve AppConfig data
- a [service](impl/AppConfigsService.java) that stores feature flag state in memory
- a deprecated timer-based poller, [`AwsAppConfigScheduler`](impl/AwsAppConfigScheduler.java), switched off in favour of the SQS listener
- properties in `application.yml`:

```yml
awsappconfig:
  appId: *******
  envId: *******
  configProfileId: *******
  region: eu-central-1
  sqs-queue-name: cc-poc-appconfig
```

> [!NOTE]
> If multiple task or container instances are required, an SNS AppConfig extension integration should be used.

## Example flags

Example flags used in these notes:

| Key/Name | Description |
| --- | --- |
| `logLevels` | Intended to override the default log level with `INFO`, `WARN` or `DEBUG` (values validated by AppConfig). The observer in `impl/LogLevelObserver.java` is a stub. |
| `newFeature` | Used in the snippets under [Toggles in the core](#toggles-in-the-core) to show four ways of switching behaviour: conditional, replace method, replace bean and replace module. These are snippets only. The classes are not in `impl/`. |
| `newPersonFeature` | When true will add a new field to a Person model, if the target person is a member the associated list of clients |
| `badFeature` | Intended to throw errors to the logs so that a CloudWatch alarm rolls the deployment back. The alarm and rollback role are in `infra/`. The application code for this flag is not included. |

## About feature flags

A feature flag is used to enable or disable functionality without deploying code. New features can be deployed without making them visible to users. Feature flags help decouple deployment from release. They are also called feature toggles.

Feature toggles can be [categorized](https://martinfowler.com/articles/feature-toggles.html#CategoriesOfToggles) as:

- **Release toggles**: used to hide incomplete features from groups of users or from all users.
- **Experiment toggles**: used for A/B testing.
- **Ops toggles**: used to control the operational aspects of a system.
- **Permissioning toggles**: used to manage what features are available for different groups of users, for example premium users.

## Using a flag in code

Some recommended guidelines stop feature flag code from becoming messy or turning into technical debt:

- **Decouple decision points from the feature flag logic.** In the example code, feature flag state is [updated independently](impl/AppConfigListener.java) from decision points.
- **Inversion of control.** Further decouple modules from the feature flagging system using [IoC](https://www.baeldung.com/inversion-control-and-dependency-injection-in-spring).
- **Minimize conditionals.** Keep the codebase maintainable by not adding `if-else` blocks directly to code, especially if a feature is long lived or requires several toggles.

### Toggles at the edge

Placing toggle points in the UI or controllers is appropriate when:

- you want to show or hide UI elements
- the toggle requires a per-request context
- the toggle requires a per-user context

An [advantage](https://martinfowler.com/articles/feature-toggles.html#TogglesAtTheEdge) of placing toggle points at the edge is that it keeps fiddly conditional logic out of the core of the system.

### Toggles in the core

Four examples of lower-level toggles. They are snippets only. The classes are not in `impl/`.

<details>
<summary><strong>Conditional: a simple <code>if</code> block</strong></summary>

In some very simple cases a simple conditional block may be appropriate.

```java
...
@Autowired
private AppConfigsService appConfigsService;
public String doSomething() {
    if (appConfigsService.getAppConfigs().getNewFeature().isEnabled()) {
        return "New Implementation";
    } else {
        return "Default Implementation";
    }
}
...
```

</details>

<details>
<summary><strong>Replace method: a proxy between two implementations</strong></summary>

To replace functionality on the method level we can introduce an interface for the target method(s), then implement a "proxy" between two (or more) implementations of that interface.

```java
...
@Autowired
private AppConfigsService appConfigsService;
@Qualifier("replaceMethodNewService")
@Autowired
private NewService newService;
@Qualifier("replaceMethodDefaultService")
@Autowired
private DefaultService defaultService;

@Override
public String doSomething() {
    if (appConfigsService.getAppConfigs().getNewFeature().isEnabled()) {
        return newService.doSomething();
    } else {
        return defaultService.doSomething();
    }
}
...
```

</details>

<details>
<summary><strong>Replace bean: a Spring <code>FactoryBean</code></strong></summary>

To replace a whole bean based on a feature flag we can leverage Spring's FactoryBean interface. Each time a bean defined using the FactoryBean method is required by another bean in the application context, Spring will ask the FactoryBean for that bean.

```java
@Component("replaceBeanFeatureFlaggedService")
public class FeatureFlaggedService extends FeatureFlagFactoryBean<Service> {
    public FeatureFlaggedService(AppConfigsService appConfigsService) {
        super(
            Service.class,
            () -> appConfigsService.getAppConfigs().getNewFeature().isEnabled(),
            new NewService(),
            new DefaultService()
        );
    }
}
```

</details>

<details>
<summary><strong>Replace module: a set of beans</strong></summary>

The FactoryBean interface can be used to replace a set of beans also.

```java
@Configuration
public class FeatureFlaggedServiceModule {
    @Autowired
    private AppConfigsService appConfigsService;
    @Bean("replaceModuleService1")
    FeatureFlagFactoryBean<Service1> service1() {
        return new FeatureFlagFactoryBean<>(
                Service1.class,
                () -> appConfigsService.getAppConfigs().getNewFeature().isEnabled(),
                new NewService1(),
                new DefaultService1());
    }
    @Bean("replaceModuleService2")
    FeatureFlagFactoryBean<Service2> service2() {
        return new FeatureFlagFactoryBean<>(
                Service2.class,
                () -> appConfigsService.getAppConfigs().getNewFeature().isEnabled(),
                new NewService2(),
                new DefaultService2());
    }
}
...
```

</details>

## Considerations

- keep toggle logic simple, don't cascade multiple feature flags
- lifecycle and cleanup should be part of the process
- feature flags will add complexity to testing/automation
- App Config Data connectivity can be encapsulated in a Spring Boot Starter?

## Limits

- The Java and Terraform are extracts. They do not build as a standalone project. The application itself and its ECS task definition are not included.
- The classes, libraries, variables, modules and template files that the excerpts refer to are not in this repo.
- `make check` checks format and syntax only. Nothing compiles the Java and nothing validates the Terraform. There are no tests.
- Known gap: cancelling a polling session interrupts its thread, but the polling loop does not exit on interrupt.
- The polling loop has no maximum number of polls. It is a to-do in the code.
- The observer in `impl/LogLevelObserver.java` is a stub.
- The four ways of switching on `newFeature` are snippets only, and the application code for `badFeature` is not included.
- If multiple task or container instances are required, an SNS AppConfig extension integration should be used instead of SQS.
- There is no licence file.

## Work on it

```bash
make check
```

`make check` checks the format and syntax of `infra/*.tf` and the syntax of `impl/*.java`. It needs `terraform` and `javac` on the PATH. It uses no network and no AWS account.

Coding agents: read [`AGENTS.md`](AGENTS.md) first. It has the commands, the layering and the rules for this repo.

## Related

- [Feature toggles](https://martinfowler.com/articles/feature-toggles.html) (martinfowler.com)
- [What are feature flags?](https://launchdarkly.com/blog/what-are-feature-flags/) (LaunchDarkly)
- [Spring Boot feature flags](https://reflectoring.io/spring-boot-feature-flags/) (reflectoring.io)
- [Best practices for validating AWS AppConfig feature flags and configuration data](https://aws.amazon.com/blogs/mt/best-practices-for-validating-aws-appconfig-feature-flags-and-configuration-data/) (AWS blog)
- [Operational flags best practices](https://launchdarkly.com/blog/operational-flags-best-practices/) (LaunchDarkly)
- [Tracking feature flags in Jira with AWS AppConfig](https://aws.amazon.com/blogs/mt/tracking-feature-flags-in-jira-with-aws-appconfig) (AWS blog)
