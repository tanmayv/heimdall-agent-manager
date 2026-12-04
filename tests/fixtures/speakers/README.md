# Synthetic speaker verification fixtures

The FLAC recordings contain no human speaker or production enrollment.
They were generated offline using the stock eSpeak NG en-us+m3 voice for
enrollment and same, and en-us+f3 for different. The verification sentence
is the same for both voices and does not occur in enrollment.

To regenerate a clip, pipe eSpeak NG output into FFmpeg:

    espeak-ng -v en-us+m3 -s 155 --stdout 'Five red birds are flying past my window.' |
      ffmpeg -nostdin -v error -i pipe:0 -ar 24000 -ac 1 -c:a flac same.flac

Use en-us+f3 and different.flac for the other clip, and this text with en-us+m3
for enrollment.flac:

> These are sample recordings for verifying the voice lock. The library opens
> at nine and closes at seven. Yesterday I counted twenty four blue bicycles
> outside the station. Next week we will walk along the river and bring a map.
> Our reservation is for three people at table seventeen. Please write zero
> five nine two on the front of the envelope. Remember to feed the dog before
> leaving for work. In winter we take the early train to the mountains.
