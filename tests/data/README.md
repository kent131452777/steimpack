# Waveform reference data

`station.mseed` contains the five-minute IU.ANMO.00.BHZ segment beginning at 06:30 UTC on 27 February 2010. The 15 miniSEED 2 records hold 6,000 samples. The first recorded sample begins at 06:30:00.019538 UTC. The file is included so the station comparison can run when a data service is unavailable.

Albuquerque Seismological Laboratory/USGS (1988), Global Seismograph Network (GSN – IRIS/USGS). Waveforms were accessed through the NSF National Geophysical Facility operated by EarthScope. [Network DOI](https://doi.org/10.7914/SN/IU) · [EarthScope data query](https://service.earthscope.org/fdsnws/dataselect/1/query?net=IU&sta=ANMO&loc=00&cha=BHZ&start=2010-02-27T06:30:00.000&end=2010-02-27T06:35:00.000)

The interoperability suite also obtains the paired binary and JSON sinusoid examples from FDSN and four legacy byte-order fixtures from EarthScope's libmseed. URLs and SHA-256 digests are pinned in `tests/reference_data.py`. [FDSN example records](https://docs.fdsn.org/projects/miniseed3/en/latest/appendix.html) · [libmseed test data](https://github.com/EarthScope/libmseed/tree/deb2146d3c0bffb5f86f070a24ccdf683fffffa6/test/data)
