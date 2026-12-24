using System.Runtime.CompilerServices;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Options;
using Microsoft.Extensions.Time.Testing;
using OuraPlatform.Ingest;
using OuraPlatform.Oura;

namespace OuraPlatform.Storage.Tests;

/// <summary>
/// What a second backfill run asks Oura for, after the first one has recorded its windows.
/// </summary>
/// <remarks>The fake clock starts at the real time because <c>ingest_window.completed_at</c> is the
/// database's <c>now()</c>.</remarks>
[Collection(TimescaleCollection.Name)]
public sealed class BackfillResumeTests(TimescaleFixture timescale) : IAsyncLifetime
{
    private readonly FakeTimeProvider _time = new(DateTimeOffset.UtcNow);
    private readonly RecordingApi _api = new();

    public Task InitializeAsync() => timescale.ResetAsync();

    public Task DisposeAsync() => Task.CompletedTask;

    private DateOnly Today => DateOnly.FromDateTime(_time.GetUtcNow().UtcDateTime);

    /// <summary>The newest window ends on the day it is fetched. After an outage longer than the
    /// reconcile window, only the backfill can fill in the rest of it.</summary>
    [Theory]
    [InlineData("daily_sleep")]
    [InlineData("heartrate")]
    public async Task No_day_is_skipped_after_downtime_longer_than_the_reconcile_window(string collection)
    {
        var firstRun = Today;
        var job = Job(backfillFrom: firstRun.AddDays(-3));
        Assert.True(await job.RunAsync(CancellationToken.None));

        _api.Requests.Clear();
        _time.Advance(TimeSpan.FromDays(45));
        Assert.True(await job.RunAsync(CancellationToken.None));

        var windows = _api.Requests.Where(r => r.Collection == collection).Select(r => r.Window).ToArray();
        for (var day = firstRun; day <= Today; day = day.AddDays(1))
        {
            Assert.True(
                windows.Any(w => w.Start <= day && day <= w.End),
                $"{collection}: {day:yyyy-MM-dd} was never requested again.");
        }
    }

    [Fact]
    public async Task A_window_recorded_long_after_it_ended_is_not_fetched_again()
    {
        var from = Today.AddDays(-100);
        var job = Job(from);
        await job.RunAsync(CancellationToken.None);

        _api.Requests.Clear();
        await job.RunAsync(CancellationToken.None);

        Assert.DoesNotContain(_api.Requests, r => r.Collection == "daily_sleep" && r.Window.Start == from);
    }

    private BackfillJob Job(DateOnly backfillFrom)
    {
        var options = Options.Create(new OuraOptions { BackfillFrom = backfillFrom });
        var windows = new IngestWindowRepository(timescale.DataSource);
        var pipeline = new IngestPipeline(
            _api,
            new RawDocumentRepository(timescale.DataSource),
            new DocumentProjector(timescale.DataSource, NullLogger<DocumentProjector>.Instance),
            windows,
            options,
            NullLogger<IngestPipeline>.Instance);

        return new BackfillJob(pipeline, windows, options, _time, NullLogger<BackfillJob>.Instance);
    }

    /// <summary>Returns no documents, so only the window bookkeeping reaches the database.</summary>
    private sealed class RecordingApi : IOuraApiClient
    {
        public List<(string Collection, DateWindow Window)> Requests { get; } = [];

        public async IAsyncEnumerable<OuraRawDocument> FetchAsync(
            OuraCollection collection,
            DateWindow window,
            [EnumeratorCancellation] CancellationToken cancellationToken)
        {
            Requests.Add((collection.Name, window));
            await Task.CompletedTask;
            yield break;
        }
    }
}
